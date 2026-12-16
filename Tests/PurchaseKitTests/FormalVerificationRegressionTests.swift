import XCTest
import StoreKit
@testable import PurchaseKit

/// 针对四维形式化验证与 Astra 6.3 复核中全部 P0/P1/P2/P3 反例的确定性回归测试套件。
@available(iOS 17.0, macOS 14.0, watchOS 10.0, tvOS 17.0, *)
final class FormalVerificationRegressionTests: XCTestCase {

    private func makeIsolatedSuite() -> (suite: String, defaults: UserDefaults) {
        let suite = "fv." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        return (suite, defaults)
    }

    // MARK: - P0-01: 已验证撤销不得被仅含验证失败的部分扫描或重启覆写

    @MainActor
    func testVerifiedRevocationIsNotOverriddenByPartialFailedScanOrRestart() async throws {
        let (suite, defaults) = makeIsolatedSuite()
        defer { defaults.removePersistentDomain(forName: suite) }
        let config = StoreKitConfiguration(namespace: suite, maxOfflineGracePeriod: 3600, storeKitInitDelay: 3600)
        let cache = PurchaseCache(userDefaults: defaults, config: config)
        let manager = StoreKitManager(catalog: .stub, config: config, purchaseCache: cache)

        try await manager.deliverTransaction(.success(.init(
            productID: "stub.month", productType: .autoRenewable,
            id: 100, purchaseDate: Date(), expirationDate: .distantFuture
        ))) {}
        try await manager.deliverTransaction(.success(.init(
            productID: "stub.month", productType: .autoRenewable,
            id: 100, purchaseDate: Date(), expirationDate: .distantFuture, revocationDate: Date()
        ))) {}
        XCTAssertFalse(manager.canAccessProFeatures())
        XCTAssertFalse(manager.hasValidSubscription())
        XCTAssertEqual(manager.subscriptionGroupStatus, .revoked)

        // 仅含验证失败条目的部分扫描不得把组状态改回 .subscribed
        do {
            try await manager.refreshEntitlements(from: AsyncStream { c in
                c.yield(.failure(StoreError.failedVerification))
                c.finish()
            })
            XCTFail("Partial scan must throw failedVerification")
        } catch StoreError.failedVerification {}

        XCTAssertFalse(manager.canAccessProFeatures())
        XCTAssertEqual(manager.subscriptionGroupStatus, .revoked)

        // 重启后也不得恢复为 .offlineProtected
        let restarted = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
        XCTAssertFalse(restarted.canAccessProFeatures())
        XCTAssertEqual(restarted.proAccessState(), .none)
    }

    // MARK: - P0-02: 退款后重放同一份旧终身正载荷不得重新授权（但真正新 ID 复购可授权）

    @MainActor
    func testReplayingOldPositiveLifetimeAfterRefundDoesNotRegrantAccess() async throws {
        let (suite, defaults) = makeIsolatedSuite()
        defer { defaults.removePersistentDomain(forName: suite) }
        let config = StoreKitConfiguration(namespace: suite, storeKitInitDelay: 3600)
        let cache = PurchaseCache(userDefaults: defaults, config: config)
        let manager = StoreKitManager(catalog: .stub, config: config, purchaseCache: cache)

        let originalDate = Date(timeIntervalSinceNow: -3600)
        let positiveTx = EntitlementTransaction(
            productID: "stub.lifetime", productType: .nonConsumable,
            id: 777, originalID: 777, purchaseDate: originalDate
        )
        let revokedTx = EntitlementTransaction(
            productID: "stub.lifetime", productType: .nonConsumable,
            id: 777, originalID: 777, purchaseDate: originalDate, revocationDate: Date()
        )

        try await manager.deliverTransaction(.success(positiveTx)) {}
        XCTAssertTrue(manager.canAccessProFeatures())
        try await manager.deliverTransaction(.success(revokedTx)) {}
        XCTAssertFalse(manager.canAccessProFeatures())
        XCTAssertFalse(cache.hasLifetimeEntitlement())

        // 重放退款前保存的旧正载荷 T (id: 777) 必须被拒绝
        try await manager.deliverTransaction(.success(positiveTx)) {}
        XCTAssertFalse(manager.canAccessProFeatures(), "退款后重放同 ID 旧终身正载荷不得再次授权")
        XCTAssertFalse(cache.hasLifetimeEntitlement())

        // 真正的新购买（新 ID: 778）必须正常授权
        let repurchaseTx = EntitlementTransaction(
            productID: "stub.lifetime", productType: .nonConsumable,
            id: 778, originalID: 778, purchaseDate: Date()
        )
        try await manager.deliverTransaction(.success(repurchaseTx)) {}
        XCTAssertTrue(manager.canAccessProFeatures(), "新 ID 的真正复购必须正常授权")
        XCTAssertTrue(cache.hasLifetimeEntitlement())
    }

    // MARK: - I1 / P1-07 / P3-01: 迟到旧交易防误删、跨重启防旧退款、同商品多来源独立、批次严格弱序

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

        try await manager.deliverTransaction(.success(.init(
            productID: "stub.month", productType: .autoRenewable,
            id: 200, originalID: 200, purchaseDate: tNew, expirationDate: future
        ))) {}
        XCTAssertTrue(manager.canAccessProFeatures())
        let validationBeforeStale = cache.getLastValidationTime()

        // 1) 迟到的过期旧交易不得删除活跃订阅，也不得续写 lastValidationTime（P1-06）
        try await Task.sleep(nanoseconds: 20_000_000)
        try await manager.deliverTransaction(.success(.init(
            productID: "stub.month", productType: .autoRenewable,
            id: 100, originalID: 100, purchaseDate: tOld, expirationDate: past
        ))) {}
        XCTAssertTrue(manager.canAccessProFeatures())
        XCTAssertEqual(cache.getLastValidationTime(), validationBeforeStale, "被忽略的旧交易不得延长验证时间")

        // 2) 迟到的已升级旧交易不得删除活跃订阅
        try await manager.deliverTransaction(.success(.init(
            productID: "stub.month", productType: .autoRenewable,
            id: 101, originalID: 101, purchaseDate: tOld, expirationDate: past, isUpgraded: true
        ))) {}
        XCTAssertTrue(manager.canAccessProFeatures())

        // 3) 迟到的旧退款交易不得删除新续订，也不得误发通知
        let refundFlag = LockedBool()
        let token = NotificationCenter.default.addObserver(
            forName: .purchaseRefunded, object: manager, queue: nil
        ) { _ in refundFlag.set(true) }
        defer { NotificationCenter.default.removeObserver(token) }

        try await manager.deliverTransaction(.success(.init(
            productID: "stub.month", productType: .autoRenewable,
            id: 102, originalID: 102, purchaseDate: tOld, expirationDate: past, revocationDate: past
        ))) {}
        XCTAssertTrue(manager.canAccessProFeatures())
        XCTAssertFalse(refundFlag.get())

        // 4) 同 ID 的真实退款必须立即生效并发通知
        try await manager.deliverTransaction(.success(.init(
            productID: "stub.month", productType: .autoRenewable,
            id: 200, originalID: 200, purchaseDate: tNew, expirationDate: future, revocationDate: Date()
        ))) {}
        XCTAssertFalse(manager.canAccessProFeatures())
        XCTAssertTrue(refundFlag.get())
    }

    @MainActor
    func testRestartPreservesVersionProtectionAgainstStaleRefundAndMultiSourceIndependence() async throws {
        let (suite, defaults) = makeIsolatedSuite()
        defer { defaults.removePersistentDomain(forName: suite) }
        let config = StoreKitConfiguration(namespace: suite, storeKitInitDelay: 3600)
        let cache = PurchaseCache(userDefaults: defaults, config: config)
        let manager = StoreKitManager(catalog: .stub, config: config, purchaseCache: cache)

        let tOld = Date(timeIntervalSinceNow: -86400 * 10)
        let tNew = Date(timeIntervalSinceNow: -3600)

        // 先交付旧买断 id=1 并退款，再以新买断 id=42 复购
        try await manager.deliverTransaction(.success(.init(
            productID: "stub.lifetime", productType: .nonConsumable, id: 1, originalID: 1, purchaseDate: tOld
        ))) {}
        try await manager.deliverTransaction(.success(.init(
            productID: "stub.lifetime", productType: .nonConsumable, id: 1, originalID: 1, purchaseDate: tOld, revocationDate: tOld
        ))) {}
        try await manager.deliverTransaction(.success(.init(
            productID: "stub.lifetime", productType: .nonConsumable, id: 42, originalID: 42, purchaseDate: tNew
        ))) {}

        // 重启 manager 后再收到旧交易 id=1 的迟到退款，不得删除新复购 id=42（P1-07）
        let restarted = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
        XCTAssertTrue(restarted.canAccessProFeatures())
        try await restarted.deliverTransaction(.success(.init(
            productID: "stub.lifetime", productType: .nonConsumable, id: 1, originalID: 1, purchaseDate: tOld, revocationDate: tOld
        ))) {}
        XCTAssertTrue(restarted.canAccessProFeatures(), "重启后迟到的旧退款不得删除新复购的终身权益")

        // 同商品双来源（本人 + 家庭共享）：撤销本人来源不得删除家庭共享来源（P1-07）
        let future = Date(timeIntervalSinceNow: 86400 * 30)
        try await restarted.deliverTransaction(.success(.init(
            productID: "stub.month", productType: .autoRenewable,
            id: 300, originalID: 300, purchaseDate: tOld, expirationDate: future, ownershipType: .familyShared
        ))) {}
        try await restarted.deliverTransaction(.success(.init(
            productID: "stub.month", productType: .autoRenewable,
            id: 301, originalID: 301, purchaseDate: tNew, expirationDate: future, ownershipType: .purchased
        ))) {}
        try await restarted.deliverTransaction(.success(.init(
            productID: "stub.month", productType: .autoRenewable,
            id: 301, originalID: 301, purchaseDate: tNew, expirationDate: future, revocationDate: Date(), ownershipType: .purchased
        ))) {}
        XCTAssertTrue(restarted.purchasedProductIDs.contains("stub.month"), "撤销本人来源不得误删同一商品的独立家庭共享来源")
        let familyShared = await restarted.checkFamilySharingStatus()
        XCTAssertTrue(familyShared)
    }

    @MainActor
    func testBatchEntitlementApplicationIsOrderIndependentAndSameIDUpgradeBeatsPositive() async throws {
        let now = Date()
        let past = Date(timeIntervalSinceNow: -86400)
        let future = Date(timeIntervalSinceNow: 86400 * 30)

        let sameIDPositive = EntitlementTransaction(
            productID: "stub.month", productType: .autoRenewable,
            id: 100, originalID: 100, purchaseDate: past, expirationDate: future
        )
        let sameIDUpgraded = EntitlementTransaction(
            productID: "stub.month", productType: .autoRenewable,
            id: 100, originalID: 100, purchaseDate: past, expirationDate: future, isUpgraded: true
        )
        let yearlyActive = EntitlementTransaction(
            productID: "stub.year", productType: .autoRenewable,
            id: 200, originalID: 200, purchaseDate: now, expirationDate: future
        )

        let permutations: [[EntitlementTransaction]] = [
            [sameIDPositive, sameIDUpgraded, yearlyActive],
            [sameIDUpgraded, sameIDPositive, yearlyActive],
            [yearlyActive, sameIDPositive, sameIDUpgraded],
            [yearlyActive, sameIDUpgraded, sameIDPositive]
        ]

        for items in permutations {
            let (suite, defaults) = makeIsolatedSuite()
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, storeKitInitDelay: 3600)
            let manager = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            try await manager.refreshEntitlements(from: AsyncStream { c in
                items.forEach { c.yield(.success($0)) }
                c.finish()
            })
            XCTAssertEqual(manager.purchasedProductIDs, ["stub.year"], "同 ID 升级标记在任意排列下都必须胜过同 ID 旧正载荷（P3-01）")
        }
    }

    // MARK: - P1-01 / P1-02 / P1-03 / P1-04 / P2-01 / P2-02: 单飞刷新并发交错全覆盖

    @MainActor
    func testEmptyStreamCreatedBeforeDeliveryCannotOverwriteNewPurchase() async throws {
        // P1-01: 服务在开流时立刻返回已结束的空流，随后交付终身购买，在 worker 提交前发生交错，不得覆盖新买断。
        let (suite, defaults) = makeIsolatedSuite()
        defer { defaults.removePersistentDomain(forName: suite) }
        let config = StoreKitConfiguration(namespace: suite, storeKitInitDelay: 3600)
        let cache = PurchaseCache(userDefaults: defaults, config: config)
        let service = ControlledEntitlementsService()
        let manager = StoreKitManager(catalog: .stub, config: config, purchaseCache: cache, storeKitService: service)

        let silentTask = Task { await manager.restoreEntitlementsSilently() }
        await service.waitUntilStreamCount(1)

        // 在流未提交前交付终身买断，并同步结束空流
        try await manager.deliverTransaction(.success(.init(productID: "stub.lifetime", productType: .nonConsumable, id: 901))) {}
        await service.finishStream(at: 0)
        // 若被替代触发二次扫描，直接以空流之外方式结束或取消 silentTask 观察交付结果
        silentTask.cancel()
        await silentTask.value

        XCTAssertTrue(manager.canAccessProFeatures(), "开流早于交付的旧空快照绝不得覆盖已交付的终身买断（P1-01）")
        XCTAssertTrue(cache.hasLifetimeEntitlement())
    }

    @MainActor
    func testLastWaiterCancellationPreventsQueuedEmptySnapshotCommit() async throws {
        // P1-02 / R11-P2-2: 使用确定性提交前屏障，确保唯一等待者在流收集完毕、tryBeginCommit() 之前取消，
        // 消除调度窗口并确定性验证 worker 绝不提交空集删除既有终身权益。
        let (suite, defaults) = makeIsolatedSuite()
        defer { defaults.removePersistentDomain(forName: suite) }
        let config = StoreKitConfiguration(namespace: suite, storeKitInitDelay: 3600)
        let cache = PurchaseCache(userDefaults: defaults, config: config)
        cache.setLastValidPurchases(["stub.lifetime"])
        cache.setLifetimeEntitlement(true)
        cache.setLastValidationTime(Date())

        let service = ControlledEntitlementsService(maxExpectedStreams: 1)
        let manager = StoreKitManager(catalog: .stub, config: config, purchaseCache: cache, storeKitService: service)
        XCTAssertTrue(manager.canAccessProFeatures())

        let preCommitGate = DeterministicAsyncGate()
        let workerFinished = LockedBool()
        manager.testBeforeSharedRefreshCommitHook = {
            await preCommitGate.enterAndWait()
        }
        manager.testOnSharedRefreshWorkerFinished = {
            workerFinished.set(true)
        }

        let waiter = Task { await manager.restoreEntitlementsSilently() }
        await service.waitUntilStreamCount(1)

        // 结束流并确定性等待 worker 收集完成、停在 tryBeginCommit() 之前，然后取消唯一等待者
        await service.finishStream(at: 0)
        await preCommitGate.waitEntered()
        waiter.cancel()
        await awaitTaskWithTimeout(waiter, timeoutSeconds: 2.0, message: "取消最后一名等待者必须立即返回") {
            await preCommitGate.release()
            await service.finishAllStreams()
        }
        await preCommitGate.release()
        await assertWaitUntil(timeoutSeconds: 2.0, "worker 必须在释放提交前屏障后结束") {
            workerFinished.get()
        }
        await service.finishAllStreams()

        XCTAssertTrue(manager.canAccessProFeatures(), "最后一名等待者取消后，排队中的空快照不得提交并抹除终身权益（P1-02 / R11-P2-2）")
        XCTAssertTrue(cache.hasLifetimeEntitlement())
    }

    @MainActor
    func testClearOfflineCachePreventsSupersededWaiterFromStartingThirdStream() async throws {
        // P1-03 / R11-P2-1: A 静默刷新，B 强制替换 A，此时 clearOfflineCache 终止 B，A 恢复后不得跨重置重开第三条流。
        let (suite, defaults) = makeIsolatedSuite()
        defer { defaults.removePersistentDomain(forName: suite) }
        let config = StoreKitConfiguration(namespace: suite, storeKitInitDelay: 3600)
        let cache = PurchaseCache(userDefaults: defaults, config: config)
        let service = ControlledEntitlementsService(maxExpectedStreams: 2)
        let manager = StoreKitManager(catalog: .stub, config: config, purchaseCache: cache, storeKitService: service)

        let silentA = Task { await manager.restoreEntitlementsSilently() }
        await service.waitUntilStreamCount(1)

        let restoreB = Task { try? await manager.restorePurchases() }
        await service.waitUntilStreamCount(2)

        manager.clearOfflineCache()
        await awaitTaskWithTimeout(silentA, timeoutSeconds: 2.0, message: "clearOfflineCache 后 silentA 必须终止") {
            await service.finishAllStreams()
        }
        await awaitTaskWithTimeout(restoreB, timeoutSeconds: 2.0, message: "clearOfflineCache 后 restoreB 必须终止") {
            await service.finishAllStreams()
        }
        await service.finishAllStreams()

        let totalStreams = await service.streamCallCount()
        XCTAssertEqual(totalStreams, 2, "clearOfflineCache 后被替换的旧等待者绝不得重新开启第三条流（P1-03）")
        XCTAssertNil(cache.getLastValidationTime(), "清理后不得被旧刷新写回校验时间")
    }

    @MainActor
    func testTwoConcurrentExplicitRestoresNeverCreateThreeStreams() async throws {
        // P2-01 / R11-P2-1: 两次并发显式恢复最多开两条流（绝不因 forceRestart 未消费而开第三条流）。
        let (suite, defaults) = makeIsolatedSuite()
        defer { defaults.removePersistentDomain(forName: suite) }
        let config = StoreKitConfiguration(namespace: suite, storeKitInitDelay: 3600)
        let cache = PurchaseCache(userDefaults: defaults, config: config)
        let service = ControlledEntitlementsService(maxExpectedStreams: 2)
        let manager = StoreKitManager(catalog: .stub, config: config, purchaseCache: cache, storeKitService: service)

        let r1 = Task { try? await manager.restorePurchases() }
        await service.waitUntilStreamCount(1)

        let r2 = Task { try? await manager.restorePurchases() }
        await service.waitUntilStreamCount(2)

        await service.finishStream(at: 1)
        await service.finishStream(at: 0)
        await awaitTaskWithTimeout(r1, timeoutSeconds: 2.0, message: "r1 必须在有界时间内结束") {
            await service.finishAllStreams()
        }
        await awaitTaskWithTimeout(r2, timeoutSeconds: 2.0, message: "r2 必须在有界时间内结束") {
            await service.finishAllStreams()
        }
        await service.finishAllStreams()

        let totalStreams = await service.streamCallCount()
        XCTAssertEqual(totalStreams, 2, "两次并发显式恢复不得产生第三次扫描（P2-01）")
    }

    @MainActor
    func testReloadProductsCancellingInitLoadStillRunsStartupEntitlementCheck() async throws {
        // P1-05: 启动商品加载被外部 reloadProducts 取代取消后，initTask 仍必须执行首次静默权益校验。
        let (suite, defaults) = makeIsolatedSuite()
        defer { defaults.removePersistentDomain(forName: suite) }
        let config = StoreKitConfiguration(namespace: suite, storeKitInitDelay: 0)
        let cache = PurchaseCache(userDefaults: defaults, config: config)
        let service = SlowFirstFetchService()
        let manager = StoreKitManager(catalog: .stub, config: config, purchaseCache: cache, storeKitService: service)

        await service.waitFirstFetchStarted()
        try await manager.reloadProducts()
        await service.releaseFirstFetch()

        // 等待启动静默权益校验运行
        let started = await service.waitEntitlementCheck(timeoutSeconds: 2.0)
        XCTAssertTrue(started, "商品重载取消旧商品加载代次后，启动权益校验不得永久缺席（P1-05）")
    }

    @MainActor
    func testDeallocatesWhileEntitlementStreamIsSuspended() async throws {
        // P2-02: 扫描流已经开始并长期挂起时释放外部引用，StoreKitManager 必须能立即析构。
        let (suite, defaults) = makeIsolatedSuite()
        defer { defaults.removePersistentDomain(forName: suite) }
        let config = StoreKitConfiguration(namespace: suite, storeKitInitDelay: 0)
        let cache = PurchaseCache(userDefaults: defaults, config: config)
        let service = ControlledEntitlementsService()

        weak var weakManager: StoreKitManager?
        var manager: StoreKitManager? = StoreKitManager(
            catalog: .stub, config: config, purchaseCache: cache, storeKitService: service
        )
        weakManager = manager

        await service.waitUntilStreamCount(1)
        manager = nil

        for _ in 0..<40 {
            if weakManager == nil { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertNil(weakManager, "在扫描流挂起期间释放外部引用，StoreKitManager 必须立即析构（P2-02）")
    }

    // MARK: - P1-06 / P1-08 / P1-10 / P1-13: 离线隔离、宽限重投、catalog 重叠、半写入不重播种

    @MainActor
    func testOfflineSubscriptionIsNotPromotedToVerifiedByUnrelatedDelivery() async throws {
        // P1-06: 仅离线 M 存在时，交付 Y 再退款 Y，不得把 M 升格为已验证订阅。
        let (suite, defaults) = makeIsolatedSuite()
        defer { defaults.removePersistentDomain(forName: suite) }
        let config = StoreKitConfiguration(namespace: suite, maxOfflineGracePeriod: 3600, storeKitInitDelay: 3600)
        let cache = PurchaseCache(userDefaults: defaults, config: config)
        cache.setLastValidPurchases(["stub.month"])
        cache.setLastValidationTime(Date())

        let manager = StoreKitManager(catalog: .stub, config: config, purchaseCache: cache)
        XCTAssertEqual(manager.proAccessState(), .offlineProtected)

        let future = Date(timeIntervalSinceNow: 86400 * 30)
        try await manager.deliverTransaction(.success(.init(
            productID: "stub.year", productType: .autoRenewable, id: 601, purchaseDate: Date(), expirationDate: future
        ))) {}
        try await manager.deliverTransaction(.success(.init(
            productID: "stub.year", productType: .autoRenewable, id: 601, purchaseDate: Date(), expirationDate: future, revocationDate: Date()
        ))) {}

        // 即使把校验时间拨到宽限之外，离线 M 也绝不能伪装成已验证 .subscription(.subscribed)
        cache.setLastValidationTime(Date(timeIntervalSinceNow: -7200))
        XCTAssertFalse(manager.canAccessProFeatures(), "离线 M 不得因无关 Y 交易被升格为已验证订阅（P1-06）")
    }

    @MainActor
    func testBillingGraceRedeliveryPreservesAccessAndExpiredNonGraceAgesOut() async throws {
        // P1-08a: currentSnapshot 证明的账单宽限交易经增量重投时不得被按过期删除。
        let (suite, defaults) = makeIsolatedSuite()
        defer { defaults.removePersistentDomain(forName: suite) }
        let config = StoreKitConfiguration(namespace: suite, storeKitInitDelay: 3600)
        let cache = PurchaseCache(userDefaults: defaults, config: config)
        let manager = StoreKitManager(catalog: .stub, config: config, purchaseCache: cache)

        let past = Date(timeIntervalSinceNow: -3600)
        let graceTx = EntitlementTransaction(
            productID: "stub.month", productType: .autoRenewable,
            id: 801, originalID: 801, purchaseDate: Date(timeIntervalSinceNow: -86400 * 31), expirationDate: past
        )
        try await manager.refreshEntitlements(from: AsyncStream { c in
            c.yield(.success(graceTx))
            c.finish()
        })
        XCTAssertTrue(manager.canAccessProFeatures())

        // 同一宽限交易经增量重投仍保持授权
        try await manager.deliverTransaction(.success(graceTx)) {}
        XCTAssertTrue(manager.canAccessProFeatures(), "同一账单宽限交易增量重投不得丢权（P1-08）")

        // P1-08b: 非宽限普通试用随时间自然老化，不再残留 trialUser 或 familyShared
        let soonExpire = Date(timeIntervalSinceNow: 0.08)
        let manager2 = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
        manager2.clearOfflineCache()
        try await manager2.deliverTransaction(.success(.init(
            productID: "stub.month", productType: .autoRenewable,
            id: 802, originalID: 802, purchaseDate: Date(), expirationDate: soonExpire, isTrial: true, ownershipType: .familyShared
        ))) {}
        XCTAssertEqual(manager2.userStatus, .trialUser)
        try await Task.sleep(nanoseconds: 140_000_000)
        let sharedAfterExpiry = await manager2.checkFamilySharingStatus()
        XCTAssertFalse(sharedAfterExpiry, "已自然过期的非宽限家庭共享试用不得继续报告 familyShared（P1-08）")
        XCTAssertFalse(manager2.hasValidSubscription())
    }

    @MainActor
    func testOverlappingCatalogCannotEscalateSubscriptionToLifetime() async throws {
        // P1-10: 同一 ID 被宿主误同时配置到订阅与终身时，不得把订阅升格为终身权益。
        let (suite, defaults) = makeIsolatedSuite()
        defer { defaults.removePersistentDomain(forName: suite) }
        let config = StoreKitConfiguration(namespace: suite, storeKitInitDelay: 3600)
        let badCatalog = PurchaseCatalog(
            subscriptionIDs: [.monthly: "shared.id", .yearly: "sub.year"],
            lifetimeIDs: [.lifetime: "shared.id"]
        )
        let cache = PurchaseCache(userDefaults: defaults, config: config)
        let manager = StoreKitManager(catalog: badCatalog, config: config, purchaseCache: cache)

        try await manager.deliverTransaction(.success(.init(
            productID: "shared.id", productType: .autoRenewable, expirationDate: .distantFuture
        ))) {}
        XCTAssertNotEqual(manager.proAccessState(), .lifetime, "重叠配置不得将订阅提升为终身（P1-10）")
        XCTAssertFalse(cache.hasLifetimeEntitlement())
    }

    @MainActor
    func testPartialWriteFailureOnLifetimeRefundDoesNotReseedLifetimeOnRestart() async throws {
        // P1-13: 终身退款时仅丢弃 lastValidPurchases 写入但允许 lifetimeEntitlement=false 落盘，
        // 重启后绝不得用残留 lastValidPurchases 重新播种终身标记。
        let (suite, _) = makeIsolatedSuite()
        let defaults = SelectiveDropDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let config = StoreKitConfiguration(namespace: suite, storeKitInitDelay: 3600)
        let cache = PurchaseCache(userDefaults: defaults, config: config)
        let manager = StoreKitManager(catalog: .stub, config: config, purchaseCache: cache)

        try await manager.deliverTransaction(.success(.init(productID: "stub.lifetime", productType: .nonConsumable, id: 950))) {}
        XCTAssertTrue(cache.hasLifetimeEntitlement())

        // 退款时阻断 lastValidPurchasesKey，但允许 lifetimeEntitlementKey 写入 false
        defaults.blockedKeys = [config.lastValidPurchasesKey]
        do {
            try await manager.deliverTransaction(.success(.init(productID: "stub.lifetime", productType: .nonConsumable, id: 950, revocationDate: Date()))) {
                XCTFail("Partial write failure must leave transaction unfinished")
            }
            XCTFail("Expected persistence error")
        } catch {}
        XCTAssertFalse(manager.canAccessProFeatures())

        // 解除阻断并重启 manager：残留的 lastValidPurchases 不得把终身重新播种为 true
        defaults.blockedKeys = []
        let restarted = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
        XCTAssertFalse(restarted.canAccessProFeatures(), "退款后显式 false 的终身位不得在重启时被残留 ID 重新播种（P1-13）")
        XCTAssertFalse(PurchaseCache(userDefaults: defaults, config: config).hasLifetimeEntitlement())
    }

    // MARK: - P2-06 / P2-08 / P3-02 / P3-03: 迁移不回流、取消透传、单调时钟、数值边界

    func testLegacyMigrationDoesNotReimportAfterClearAllCache() {
        // P2-06: 命名空间键已有值时首次构造保留旧键；clearAllCache 后重建缓存绝不得把旧键重新导入。
        let (suite, defaults) = makeIsolatedSuite()
        defer { defaults.removePersistentDomain(forName: suite) }
        let config = StoreKitConfiguration(namespace: suite)
        defaults.set(["stub.lifetime"], forKey: "lastValidPurchases")
        defaults.set([String](), forKey: config.lastValidPurchasesKey)

        let cache1 = PurchaseCache(userDefaults: defaults, config: config)
        XCTAssertTrue(cache1.getLastValidPurchases().isEmpty)
        cache1.clearAllCache()

        let cache2 = PurchaseCache(userDefaults: defaults, config: config)
        XCTAssertTrue(cache2.getLastValidPurchases().isEmpty, "clearAllCache 后重建缓存不得重新导入历史旧键（P2-06）")
    }

    @MainActor
    func testRestorePropagatesCancellationErrorAndMapsStoreKitErrorAccurately() async throws {
        // P2-08: CancellationError 原样传播；StoreKitError.userCancelled / networkError 精准映射。
        let (suite, defaults) = makeIsolatedSuite()
        defer { defaults.removePersistentDomain(forName: suite) }
        let config = StoreKitConfiguration(namespace: suite, storeKitInitDelay: 3600)
        let cache = PurchaseCache(userDefaults: defaults, config: config)

        let skCancelManager = StoreKitManager(
            catalog: .stub, config: config, purchaseCache: cache,
            storeKitService: ThrowingSyncService(error: StoreKitError.userCancelled)
        )
        do {
            try await skCancelManager.restorePurchases()
            XCTFail("Expected userCancelled")
        } catch StoreError.userCancelled {}

        let skNetManager = StoreKitManager(
            catalog: .stub, config: config, purchaseCache: cache,
            storeKitService: ThrowingSyncService(error: StoreKitError.networkError(URLError(.timedOut)))
        )
        do {
            try await skNetManager.restorePurchases()
            XCTFail("Expected networkError")
        } catch StoreError.networkError {}

        // 任务本身已取消时，restorePurchases 必须原样抛 CancellationError 且不调用 sync（P1-12 / P2-08）
        let syncCounter = CountingFastService()
        let cancelManager = StoreKitManager(catalog: .stub, config: config, purchaseCache: cache, storeKitService: syncCounter)
        let cancelledTask = Task {
            try await withTaskCancellationHandler {
                try await cancelManager.restorePurchases()
            } onCancel: {}
        }
        cancelledTask.cancel()
        do {
            try await cancelledTask.value
        } catch is CancellationError {
            // expected
        } catch {
            XCTFail("取消任务应原样抛出 CancellationError 而非 \(error)")
        }
    }

    func testPurchaseCacheClockRollbackAndMonotonicExpiry() {
        // I7 & P3-02: 1) 验证时间在未来 -> fail closed；2) 同进程已观察到过期后墙钟回拨不得复活。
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
        let futureDate = Date(timeIntervalSinceNow: 86400 * 30)

        cache.setLastValidationTime(futureDate)
        let protection = cache.getOfflineProtectionStatus(maxGracePeriod: config.maxOfflineGracePeriod)
        XCTAssertFalse(protection.isProtected)
        XCTAssertNil(protection.remainingTime)

        cache.setLastLoginRejectionTime(futureDate)
        XCTAssertFalse(cache.isInLoginCooldown())

        cache.setLastValidPurchases(["stub.month"])
        XCTAssertTrue(cache.shouldValidateOnStartup())
        cache.setLastForegroundCheckTime(futureDate)
        XCTAssertTrue(cache.shouldCheckOnForeground())

        // 同进程观察到某验证时间戳已过期（maxGracePeriod=10, 已过 15 秒），即使后续用更大宽限也不得复活同一过期时间戳
        let expiredValidation = Date(timeIntervalSinceNow: -15)
        cache.setLastValidationTime(expiredValidation)
        XCTAssertFalse(cache.getOfflineProtectionStatus(maxGracePeriod: 10).isProtected)
        XCTAssertFalse(cache.getOfflineProtectionStatus(maxGracePeriod: 60).isProtected, "同进程已观察到过期后不得再次复活（P3-02）")
    }

    func testPricingFormatterRejectsOverflowAndNegativePrices() {
        // I12 & P3-03
        let formatter = PricingFormatter(locale: Locale(identifier: "en_US"))
        XCTAssertEqual(formatter.formatCurrency(Double.nan), "")
        XCTAssertEqual(formatter.formatCurrency(Double.infinity), "")
        XCTAssertEqual(formatter.formatCurrency(-Double.infinity), "")
        XCTAssertEqual(formatter.formatCurrency(Decimal.nan), "")
        XCTAssertFalse(formatter.formatCurrency(1e30 as Double).isEmpty)

        // 负折后价不得算出 >100% 折扣
        XCTAssertEqual(formatter.formatDiscountPercentage(1.0, discountedPrice: -0.5), "")
        // 极大有限年付价 * 2 溢出不得返回 infinity 节省
        let overflowComparison = formatter.calculateLifetimeSavings(lifetimePrice: 1.0, yearlyPrice: .greatestFiniteMagnitude)
        XCTAssertEqual(overflowComparison.savings, 0)
        XCTAssertEqual(overflowComparison.equivalentYears, 0)
        // 负终身价与负年付价均拒绝
        XCTAssertEqual(formatter.calculateLifetimeSavings(lifetimePrice: -5, yearlyPrice: 99).savings, 0)
        XCTAssertNil(formatter.yearlySavingsAmount(monthlyPrice: 5, yearlyPrice: -1))
        XCTAssertNil(formatter.yearlySavingsPercentage(monthlyPrice: 5, yearlyPrice: -1))
    }

    // MARK: - I2 / I4 / I5 / I6 / L2 / L3 / C1 / C2: 原形式化回归全保留

    @MainActor
    func testLifetimeFlagWriteFailureBlocksFinish() async throws {
        let (suite, _) = makeIsolatedSuite()
        let defaults = SelectiveDropDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let config = StoreKitConfiguration(namespace: suite, storeKitInitDelay: 3600)
        let cache = PurchaseCache(userDefaults: defaults, config: config)
        let manager = StoreKitManager(catalog: .stub, config: config, purchaseCache: cache)

        defaults.blockedKeys = [config.lifetimeEntitlementKey]
        do {
            try await manager.deliverTransaction(.success(.init(productID: "stub.lifetime", productType: .nonConsumable))) {
                XCTFail("终身标记未持久化时不得 finish 交易")
            }
            XCTFail("应抛出持久化错误")
        } catch {}
        XCTAssertFalse(cache.hasLifetimeEntitlement())
    }

    @MainActor
    func testConcurrentSilentRefreshCoalescesAndWaitsUntilCommit() async throws {
        let (suite, defaults) = makeIsolatedSuite()
        defer { defaults.removePersistentDomain(forName: suite) }
        let config = StoreKitConfiguration(namespace: suite, storeKitInitDelay: 3600)
        let cache = PurchaseCache(userDefaults: defaults, config: config)
        let service = ControlledEntitlementsService(maxExpectedStreams: 1)
        let manager = StoreKitManager(catalog: .stub, config: config, purchaseCache: cache, storeKitService: service)

        let hostCompleted = LockedBool()
        let hostRefresh = Task {
            await manager.restoreEntitlementsSilently()
            hostCompleted.set(true)
        }
        await service.waitUntilStreamCount(1)

        let secondRefresh = Task { await manager.restoreEntitlementsSilently() }
        await assertWaitUntil(timeoutSeconds: 2.0, "第二名静默刷新调用方必须合并加入同一活跃扫描（R11-P2-1）") {
            manager.activeRefreshWaiterCountForTesting == 2
        }

        XCTAssertFalse(hostCompleted.get(), "流未结束提交前，hostRefresh 不得提前返回")
        let streamCount = await service.streamCallCount()
        XCTAssertEqual(streamCount, 1)

        await service.finishStream(at: 0)
        await awaitTaskWithTimeout(hostRefresh, timeoutSeconds: 2.0, message: "hostRefresh 必须完成") {
            await service.finishAllStreams()
        }
        await awaitTaskWithTimeout(secondRefresh, timeoutSeconds: 2.0, message: "secondRefresh 必须完成") {
            await service.finishAllStreams()
        }
        await service.finishAllStreams()
        XCTAssertTrue(hostCompleted.get())
        XCTAssertNotNil(cache.getLastValidationTime())
    }

    @MainActor
    func testHandleOfflineValidationPreservesFlagOnlyLifetimeAndRespectsRevocation() async throws {
        let (suite, defaults) = makeIsolatedSuite()
        defer { defaults.removePersistentDomain(forName: suite) }
        let config = StoreKitConfiguration(namespace: suite, maxOfflineGracePeriod: 3600, storeKitInitDelay: 3600)
        let cache = PurchaseCache(userDefaults: defaults, config: config)
        cache.setLifetimeEntitlement(true)

        let manager = StoreKitManager(catalog: .stub, config: config, purchaseCache: cache)
        await manager.handleOfflineValidation()
        XCTAssertTrue(manager.canAccessProFeatures())
        XCTAssertEqual(manager.proAccessState(), .lifetime)
        XCTAssertFalse(manager.hasValidSubscription(), "纯终身用户不应被 hasValidSubscription() 误报为有效订阅（P2-13）")

        manager.clearOfflineCache()
        try await manager.deliverTransaction(.success(.init(productID: "stub.month", productType: .autoRenewable, expirationDate: .distantFuture))) {}
        try await manager.deliverTransaction(.success(.init(productID: "stub.month", productType: .autoRenewable, revocationDate: Date()))) {}
        cache.setLastValidPurchases(["stub.month"])
        cache.setLastValidationTime(Date())
        await manager.handleOfflineValidation()
        XCTAssertFalse(manager.canAccessProFeatures())
        XCTAssertEqual(manager.userStatus, .expiredSubscriber)
    }

    @MainActor
    func testSecondColdStartPreservesExpiredSubscriberFromDurableHistory() {
        let (suite, defaults) = makeIsolatedSuite()
        defer { defaults.removePersistentDomain(forName: suite) }
        let config = StoreKitConfiguration(namespace: suite, maxOfflineGracePeriod: 3600, storeKitInitDelay: 3600)
        let cache = PurchaseCache(userDefaults: defaults, config: config)
        cache.recordSubscriptionHistory(["stub.month"])

        let manager = StoreKitManager(catalog: .stub, config: config, purchaseCache: cache)
        XCTAssertEqual(manager.userStatus, .expiredSubscriber)
    }

    @MainActor
    func testLoginCooldownDoesNotBlockSilentOrForegroundRefreshAndFamilyLifetimeDetected() async throws {
        let (suite, defaults) = makeIsolatedSuite()
        defer { defaults.removePersistentDomain(forName: suite) }
        let config = StoreKitConfiguration(namespace: suite, loginCooldownPeriod: 1800, storeKitInitDelay: 3600)
        let cache = PurchaseCache(userDefaults: defaults, config: config)
        cache.setLastLoginRejectionTime(Date())
        XCTAssertTrue(cache.isInLoginCooldown())

        let service = CountingFastService()
        let manager = StoreKitManager(catalog: .stub, config: config, purchaseCache: cache, storeKitService: service)

        await manager.restoreEntitlementsSilently()
        let afterSilent = await service.entitlementCallCount()
        XCTAssertEqual(afterSilent, 1)

        cache.setLastValidationTime(nil)
        cache.setLastForegroundCheckTime(nil)
        await manager.handleAppWillEnterForeground()
        let afterForeground = await service.entitlementCallCount()
        XCTAssertEqual(afterForeground, 2)

        try await manager.deliverTransaction(.success(.init(
            productID: "stub.lifetime", productType: .nonConsumable, id: 500, purchaseDate: Date(), ownershipType: .familyShared
        ))) {}
        let isFamilyShared = await manager.checkFamilySharingStatus()
        XCTAssertTrue(isFamilyShared)
    }

    // MARK: - Astra Round 2 对抗性深度回归（R2-01..R2-33 全闭环）

    @MainActor
    func testHalfWriteRefundsAndLostTombstoneSurviveRestart() async throws {
        // R2-01: 终身退款时仅阻断 lifetimeEntitlementKey -> 重启后必须仍拒绝
        do {
            let (suite, _) = makeIsolatedSuite()
            let defaults = SelectiveDropDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, maxOfflineGracePeriod: 3600, storeKitInitDelay: 3600)
            let m = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            try await m.deliverTransaction(.success(.init(productID: "stub.lifetime", productType: .nonConsumable, id: 1, purchaseDate: Date()))) {}
            defaults.blockedKeys = [config.lifetimeEntitlementKey]
            do {
                try await m.deliverTransaction(.success(.init(productID: "stub.lifetime", productType: .nonConsumable, id: 1, purchaseDate: Date(), revocationDate: Date()))) {}
                XCTFail("Expected write failure")
            } catch {}
            XCTAssertFalse(m.canAccessProFeatures())
            defaults.blockedKeys = []
            let restarted = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            XCTAssertEqual(restarted.proAccessState(), .none)
        }

        // R2-02: 订阅退款时仅阻断 lastValidPurchasesKey -> 重启后必须仍拒绝
        do {
            let (suite, _) = makeIsolatedSuite()
            let defaults = SelectiveDropDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, maxOfflineGracePeriod: 3600, storeKitInitDelay: 3600)
            let m = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            try await m.deliverTransaction(.success(.init(productID: "stub.month", productType: .autoRenewable, id: 2, purchaseDate: Date(), expirationDate: .distantFuture))) {}
            defaults.blockedKeys = [config.lastValidPurchasesKey]
            do {
                try await m.deliverTransaction(.success(.init(productID: "stub.month", productType: .autoRenewable, id: 2, purchaseDate: Date(), expirationDate: .distantFuture, revocationDate: Date()))) {}
                XCTFail("Expected write failure")
            } catch {}
            XCTAssertFalse(m.canAccessProFeatures())
            defaults.blockedKeys = []
            let restarted = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            XCTAssertEqual(restarted.proAccessState(), .none)
        }

        // R2-03: 阻断 revokedTransactionIDsKey 时退款不得 finish
        do {
            let (suite, _) = makeIsolatedSuite()
            let defaults = SelectiveDropDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, maxOfflineGracePeriod: 3600, storeKitInitDelay: 3600)
            let m = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            try await m.deliverTransaction(.success(.init(productID: "stub.lifetime", productType: .nonConsumable, id: 10, purchaseDate: Date()))) {}
            defaults.blockedKeys = [config.revokedTransactionIDsKey]
            var ack = false
            try? await m.deliverTransaction(.success(.init(productID: "stub.lifetime", productType: .nonConsumable, id: 10, purchaseDate: Date(), revocationDate: Date()))) { ack = true }
            XCTAssertFalse(ack, "墓碑未持久化时不得 finish 退款交易")
        }
    }

    @MainActor
    func testTombstoneResistsIgnoredOldRefundPartialPositiveClearAndMultiManager() async throws {
        // R2-04: 被忽略的旧退款也必须记录墓碑，防止新交易退款后重放旧正载荷
        let (suite, defaults) = makeIsolatedSuite()
        defer { defaults.removePersistentDomain(forName: suite) }
        let config = StoreKitConfiguration(namespace: suite, maxOfflineGracePeriod: 60, storeKitInitDelay: 3600)
        let cache = PurchaseCache(userDefaults: defaults, config: config)
        let m = StoreKitManager(catalog: .stub, config: config, purchaseCache: cache)

        let tOld = Date(timeIntervalSinceNow: -1000)
        let tNew = Date(timeIntervalSinceNow: -100)
        try await m.deliverTransaction(.success(.init(productID: "stub.lifetime", productType: .nonConsumable, id: 42, purchaseDate: tNew))) {}
        try await m.deliverTransaction(.success(.init(productID: "stub.lifetime", productType: .nonConsumable, id: 1, purchaseDate: tOld, revocationDate: tOld))) {}
        XCTAssertTrue(m.canAccessProFeatures())
        XCTAssertTrue(cache.getRevokedTransactionIDs().contains(1))
        try await m.deliverTransaction(.success(.init(productID: "stub.lifetime", productType: .nonConsumable, id: 42, purchaseDate: tNew, revocationDate: Date()))) {}
        XCTAssertFalse(m.canAccessProFeatures())
        try await m.deliverTransaction(.success(.init(productID: "stub.lifetime", productType: .nonConsumable, id: 1, purchaseDate: tOld))) {}
        XCTAssertEqual(m.proAccessState(), .none)

        // R2-06: clearOfflineCache 后重放已撤销旧正载荷仍被拒绝
        m.clearOfflineCache()
        try await m.deliverTransaction(.success(.init(productID: "stub.lifetime", productType: .nonConsumable, id: 1, purchaseDate: tOld))) {}
        XCTAssertEqual(m.proAccessState(), .none)

        // R2-05 & R2-33: 部分扫描含已撤销 ID 正载荷不得撤销墓碑或恢复访问
        do {
            try await m.refreshEntitlements(from: AsyncStream { c in
                c.yield(.success(.init(productID: "stub.lifetime", productType: .nonConsumable, id: 1, purchaseDate: tOld)))
                c.yield(.failure(StoreError.failedVerification))
                c.finish()
            })
        } catch StoreError.failedVerification {}
        XCTAssertEqual(m.proAccessState(), .none)
        XCTAssertTrue(cache.getRevokedTransactionIDs().contains(1))

        // R2-30: 同一命名空间双 manager，其中一个退款终身，另一个交付订阅不得把终身写回 true
        try await m.deliverTransaction(.success(.init(productID: "stub.lifetime", productType: .nonConsumable, id: 50, purchaseDate: Date()))) {}
        let n = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
        try await m.deliverTransaction(.success(.init(productID: "stub.lifetime", productType: .nonConsumable, id: 50, purchaseDate: Date(), revocationDate: Date()))) {}
        try await n.deliverTransaction(.success(.init(productID: "stub.month", productType: .autoRenewable, id: 51, purchaseDate: Date(), expirationDate: .distantFuture))) {}
        XCTAssertFalse(cache.hasLifetimeEntitlement())
        XCTAssertNotEqual(StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config)).proAccessState(), .lifetime)
    }

    @MainActor
    func testIndependentSourcesColdVersionPreservationAndOfflineGraceIsolation() async throws {
        // R2-07 & R2-08: 独立家庭共享来源早于本人来源时不被吞掉
        let (suite, defaults) = makeIsolatedSuite()
        defer { defaults.removePersistentDomain(forName: suite) }
        let config = StoreKitConfiguration(namespace: suite, maxOfflineGracePeriod: 60, storeKitInitDelay: 3600)
        let cache = PurchaseCache(userDefaults: defaults, config: config)
        let m = StoreKitManager(catalog: .stub, config: config, purchaseCache: cache)

        let tOld = Date(timeIntervalSinceNow: -2000)
        let tNew = Date(timeIntervalSinceNow: -100)
        try await m.deliverTransaction(.success(.init(productID: "stub.lifetime", productType: .nonConsumable, id: 42, originalID: 42, purchaseDate: tNew, ownershipType: .purchased))) {}
        try await m.deliverTransaction(.success(.init(productID: "stub.lifetime", productType: .nonConsumable, id: 1, originalID: 1, purchaseDate: tOld, ownershipType: .familyShared))) {}
        try await m.deliverTransaction(.success(.init(productID: "stub.lifetime", productType: .nonConsumable, id: 42, originalID: 42, purchaseDate: tNew, revocationDate: Date(), ownershipType: .purchased))) {}
        XCTAssertEqual(m.proAccessState(), .lifetime)

        // R2-09: 冷启动后交付无关年付不得抹除终身的已存版本号
        m.clearOfflineCache()
        try await m.deliverTransaction(.success(.init(productID: "stub.lifetime", productType: .nonConsumable, id: 420, originalID: 420, purchaseDate: tNew))) {}
        let restarted = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
        try await restarted.deliverTransaction(.success(.init(productID: "stub.year", productType: .autoRenewable, id: 5, originalID: 5, purchaseDate: Date(), expirationDate: .distantFuture))) {}
        XCTAssertEqual(cache.getActiveTransactionVersions()["stub.lifetime"]?.id, 420)
        try await restarted.deliverTransaction(.success(.init(productID: "stub.lifetime", productType: .nonConsumable, id: 100, originalID: 100, purchaseDate: tOld, revocationDate: tOld))) {}
        XCTAssertEqual(restarted.proAccessState(), .lifetime)

        // R2-10: 离线 M 剩余 ~5s 时交付再退款 Y，不得延长离线 M 的宽限期且前后实例结论一致
        let (suite2, defaults2) = makeIsolatedSuite()
        defer { defaults2.removePersistentDomain(forName: suite2) }
        let config2 = StoreKitConfiguration(namespace: suite2, maxOfflineGracePeriod: 60, storeKitInitDelay: 3600)
        let cache2 = PurchaseCache(userDefaults: defaults2, config: config2)
        cache2.setLastValidPurchases(["stub.month"])
        cache2.setLastValidationTime(Date(timeIntervalSinceNow: -55))
        let m2 = StoreKitManager(catalog: .stub, config: config2, purchaseCache: cache2)
        try await m2.deliverTransaction(.success(.init(productID: "stub.year", productType: .autoRenewable, id: 7, purchaseDate: Date(), expirationDate: .distantFuture))) {}
        try await m2.deliverTransaction(.success(.init(productID: "stub.year", productType: .autoRenewable, id: 7, purchaseDate: Date(), expirationDate: .distantFuture, revocationDate: Date()))) {}
        let n2 = StoreKitManager(catalog: .stub, config: config2, purchaseCache: PurchaseCache(userDefaults: defaults2, config: config2))
        let remaining = n2.getOfflineProtectionStatus().remainingTime ?? -1
        XCTAssertLessThanOrEqual(remaining, 5.5)
        XCTAssertEqual(m2.canAccessProFeatures(), n2.canAccessProFeatures())
    }

    @MainActor
    func testExpiryPruningPreservesColdLifetimeAndDeduplicatesRefundAndUpgrades() async throws {
        // R2-12 & R2-20: 订阅自然过期后清除订阅访问与缓存但保留冷启动终身；R2-25: 重复退款只发一次通知
        let (suite, defaults) = makeIsolatedSuite()
        defer { defaults.removePersistentDomain(forName: suite) }
        let config = StoreKitConfiguration(namespace: suite, maxOfflineGracePeriod: 60, storeKitInitDelay: 3600)
        let cache = PurchaseCache(userDefaults: defaults, config: config)
        cache.setLifetimeEntitlement(true)
        let m = StoreKitManager(catalog: .stub, config: config, purchaseCache: cache)
        let exp = Date(timeIntervalSinceNow: 0.08)
        try await m.deliverTransaction(.success(.init(productID: "stub.month", productType: .autoRenewable, id: 13, purchaseDate: Date(), expirationDate: exp, isTrial: true))) {}
        XCTAssertEqual(m.proAccessState(), .lifetime)
        try await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertEqual(m.proAccessState(), .lifetime, "订阅过期清理不得误删冷启动恢复的终身权益（R2-12）")
        XCTAssertNotEqual(m.userStatus, .trialUser)

        // R2-19: 混合缓存终身 + 离线订阅时 hasValidSubscription 为 true
        cache.setLastValidPurchases(["stub.lifetime", "stub.month"])
        cache.setLifetimeEntitlement(true)
        cache.setLastValidationTime(Date())
        let mixed = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
        XCTAssertTrue(mixed.hasValidSubscription())

        // R2-21: 同 ID 的 isUpgraded 即使 signedDate 更早也胜过正载荷
        let (suite3, defaults3) = makeIsolatedSuite()
        defer { defaults3.removePersistentDomain(forName: suite3) }
        let config3 = StoreKitConfiguration(namespace: suite3, storeKitInitDelay: 3600)
        let m3 = StoreKitManager(catalog: .stub, config: config3, purchaseCache: PurchaseCache(userDefaults: defaults3, config: config3))
        var pos = EntitlementTransaction(productID: "stub.month", productType: .autoRenewable, id: 3, purchaseDate: Date(), expirationDate: .distantFuture)
        pos.signedDate = Date(timeIntervalSince1970: 105)
        var up = EntitlementTransaction(productID: "stub.month", productType: .autoRenewable, id: 3, purchaseDate: Date(), expirationDate: .distantFuture, isUpgraded: true)
        up.signedDate = Date(timeIntervalSince1970: 100)
        try await m3.refreshEntitlements(from: AsyncStream { c in
            c.yield(.success(up))
            c.yield(.success(pos))
            c.finish()
        })
        XCTAssertFalse(m3.canAccessProFeatures())

        // R2-25: 同一退款重复投递只发一次 purchaseRefunded 通知
        let counter = LockedInt()
        let tok = NotificationCenter.default.addObserver(forName: .purchaseRefunded, object: m3, queue: nil) { _ in counter.inc() }
        defer { NotificationCenter.default.removeObserver(tok) }
        try await m3.deliverTransaction(.success(.init(productID: "stub.lifetime", productType: .nonConsumable, id: 55, purchaseDate: Date()))) {}
        let refund = EntitlementTransaction(productID: "stub.lifetime", productType: .nonConsumable, id: 55, purchaseDate: Date(), revocationDate: Date())
        try await m3.deliverTransaction(.success(refund)) {}
        try await m3.deliverTransaction(.success(refund)) {}
        XCTAssertEqual(counter.get(), 1)
    }

    @MainActor
    func testIdempotentDeliveryDoesNotRetireFlightAndTwoRestoresNeverOpenThirdStream() async throws {
        // R2-29: 重复投递同一未变交易不退役在途扫描、不改验证时间
        let (suite, defaults) = makeIsolatedSuite()
        defer { defaults.removePersistentDomain(forName: suite) }
        let config = StoreKitConfiguration(namespace: suite, storeKitInitDelay: 3600)
        let cache = PurchaseCache(userDefaults: defaults, config: config)
        let service = ControlledEntitlementsService()
        let m = StoreKitManager(catalog: .stub, config: config, purchaseCache: cache, storeKitService: service)

        let tx = EntitlementTransaction(productID: "stub.month", productType: .autoRenewable, id: 80, originalID: 80, purchaseDate: Date(), expirationDate: .distantFuture)
        try await m.deliverTransaction(.success(tx)) {}
        let prevValidation = cache.getLastValidationTime()
        let refreshTask = Task { await m.forceRefreshPurchases() }
        await service.waitUntilStreamCount(1)

        try await Task.sleep(nanoseconds: 20_000_000)
        try await m.deliverTransaction(.success(tx)) {}
        try await Task.sleep(nanoseconds: 20_000_000)
        let streams = await service.streamCallCount()
        XCTAssertEqual(streams, 1, "幂等重复交易不得退役在途扫描")
        XCTAssertEqual(cache.getLastValidationTime(), prevValidation)
        refreshTask.cancel()
        await service.finishStream(at: 0)
        await refreshTask.value

        // R2-26: 两次并发显式恢复，即使第二次立刻完成，也绝不产生第三次扫描（重复 20 轮压测）
        for _ in 0..<20 {
            let (s, d) = makeIsolatedSuite()
            defer { d.removePersistentDomain(forName: s) }
            let cfg = StoreKitConfiguration(namespace: s, storeKitInitDelay: 3600)
            let svc = SecondInstantRestoreService()
            let mgr = StoreKitManager(catalog: .stub, config: cfg, purchaseCache: PurchaseCache(userDefaults: d, config: cfg), storeKitService: svc)

            let first = Task(priority: .background) { try await mgr.restorePurchases() }
            await svc.waitFirstStarted()
            let second = Task(priority: .userInitiated) { try await mgr.restorePurchases() }
            try await second.value
            try await first.value
            let total = await svc.totalStreams()
            XCTAssertLessThanOrEqual(total, 2, "两次并发显式恢复绝不得产生第三次扫描（R2-26）")
        }
    }

    @MainActor
    func testPartialMigrationFailureDoesNotReimportAlreadyHandledLegacyKey() {
        // R2-14: 部分旧键写入失败时，目标已存在的旧键也必须标记已处理，clearAllCache 后不得回流
        let (suite, _) = makeIsolatedSuite()
        let defaults = SelectiveDropDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let config = StoreKitConfiguration(namespace: suite)
        defaults.set(["stub.lifetime"], forKey: "lastValidPurchases")
        defaults.set([String](), forKey: config.lastValidPurchasesKey)
        defaults.set(Date(), forKey: "lastForegroundCheck")
        defaults.blockedKeys = [config.lastForegroundCheckKey]

        let cache = PurchaseCache(userDefaults: defaults, config: config)
        XCTAssertTrue(cache.getLastValidPurchases().isEmpty)
        cache.clearAllCache()
        defaults.blockedKeys = []

        let restarted = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
        XCTAssertEqual(restarted.proAccessState(), .none)
    }

    @MainActor
    func testPeriodicRefundCheckAndProductFetchDeallocateCleanly() async throws {
        // R2-17: startPeriodicRefundCheck 挂起在流期间释放外部引用立即析构
        let (suite, defaults) = makeIsolatedSuite()
        defer { defaults.removePersistentDomain(forName: suite) }
        let config = StoreKitConfiguration(namespace: suite, refundCheckDelay: 0, storeKitInitDelay: 3600)
        let cache = PurchaseCache(userDefaults: defaults, config: config)
        cache.setLifetimeEntitlement(true)
        let service = ControlledEntitlementsService()

        weak var weakManager: StoreKitManager?
        var manager: StoreKitManager? = StoreKitManager(catalog: .stub, config: config, purchaseCache: cache, storeKitService: service)
        weakManager = manager
        manager?.startPeriodicRefundCheck()
        await service.waitUntilStreamCount(1)
        manager = nil

        for _ in 0..<40 {
            if weakManager == nil { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertNil(weakManager, "startPeriodicRefundCheck 挂起在流期间释放外部引用必须立即析构（R2-17）")

        // R3-P2-1: 商品 fetchProducts 挂起期间释放 manager 必须取消底层 fetchProducts 任务
        let (suite2, defaults2) = makeIsolatedSuite()
        defer { defaults2.removePersistentDomain(forName: suite2) }
        let config2 = StoreKitConfiguration(namespace: suite2, storeKitInitDelay: 0)
        let fetchService = CancellableFetchService()
        weak var weakManager2: StoreKitManager?
        var manager2: StoreKitManager? = StoreKitManager(
            catalog: .stub, config: config2, purchaseCache: PurchaseCache(userDefaults: defaults2, config: config2),
            storeKitService: fetchService
        )
        weakManager2 = manager2
        await fetchService.waitFetchStarted()
        manager2 = nil
        for _ in 0..<40 {
            if weakManager2 == nil { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertNil(weakManager2, "商品加载挂起期间释放外部引用必须立即析构")
        let cancelled = await fetchService.waitFetchCancelled(timeoutSeconds: 1.0)
        XCTAssertTrue(cancelled, "deinit 必须真实取消底层 fetchProducts 任务（R2-18 / P2-1）")
    }

    @MainActor
    func testRound3P0AndP1RegressionGuards() async throws {
        // R3-P0-1: 0.4.1 旧缓存（无 activeSourceVersions）升级后退款半写入（lifetime=false 落盘失败），重启仍必须拒绝
        do {
            let (suite, _) = makeIsolatedSuite()
            let defaults = SelectiveDropDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, maxOfflineGracePeriod: 3600, storeKitInitDelay: 3600)
            // 模拟 0.4.1 遗留缓存：仅有 lastValidPurchases + lifetimeEntitlement，尚无 activeSourceVersions
            defaults.set(["stub.lifetime"], forKey: config.lastValidPurchasesKey)
            defaults.set(true as Any, forKey: config.lifetimeEntitlementKey)

            let cache = PurchaseCache(userDefaults: defaults, config: config)
            let m = StoreKitManager(catalog: .stub, config: config, purchaseCache: cache)
            XCTAssertEqual(m.proAccessState(), .lifetime)

            defaults.blockedKeys = [config.lifetimeEntitlementKey]
            do {
                try await m.deliverTransaction(.success(.init(
                    productID: "stub.lifetime", productType: .nonConsumable, id: 88, purchaseDate: Date(), revocationDate: Date()
                ))) {}
                XCTFail("Expected persistence error")
            } catch {}
            defaults.blockedKeys = []

            let restarted = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            XCTAssertEqual(restarted.proAccessState(), .none, "旧版缓存升级后退款半写入，重启后必须由撤销元数据否决残留终身标记（R3-P0-1）")
        }

        // R3-P0-2: 同命名空间双 manager，A 收集了退款前正交易（旧 signedDate），B 先完成退款（新 signedDate），
        // A 最后提交完整快照不得解除墓碑重新授权
        do {
            let (suite, defaults) = makeIsolatedSuite()
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, storeKitInitDelay: 3600)
            let managerA = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            let managerB = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))

            let preRevokeSigned = Date(timeIntervalSinceNow: -100)
            let revokeSigned = Date(timeIntervalSinceNow: -10)
            try await managerB.deliverTransaction(.success(.init(
                productID: "stub.lifetime", productType: .nonConsumable, id: 91, purchaseDate: preRevokeSigned, signedDate: preRevokeSigned
            ))) {}
            try await managerB.deliverTransaction(.success(.init(
                productID: "stub.lifetime", productType: .nonConsumable, id: 91, purchaseDate: preRevokeSigned, signedDate: revokeSigned, revocationDate: revokeSigned
            ))) {}
            XCTAssertEqual(managerB.proAccessState(), .none)

            // Manager A 随后提交包含退款前旧正交易的完整快照
            try await managerA.refreshEntitlements(from: AsyncStream { c in
                c.yield(.success(.init(
                    productID: "stub.lifetime", productType: .nonConsumable, id: 91, purchaseDate: preRevokeSigned, signedDate: preRevokeSigned
                )))
                c.finish()
            })
            XCTAssertEqual(managerA.proAccessState(), .none, "迟到的旧完整快照绝不得解除更新的退款墓碑（R3-P0-2）")
        }

        // R3-P1-1: 同商品本人(42) + 家庭共享(1) 并存，退款 42 后重启仍保留家庭共享 1
        do {
            let (suite, defaults) = makeIsolatedSuite()
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, storeKitInitDelay: 3600)
            let m = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            let tOld = Date(timeIntervalSinceNow: -2000)
            let tNew = Date(timeIntervalSinceNow: -100)
            try await m.deliverTransaction(.success(.init(
                productID: "stub.lifetime", productType: .nonConsumable, id: 42, originalID: 42, purchaseDate: tNew, ownershipType: .purchased
            ))) {}
            try await m.deliverTransaction(.success(.init(
                productID: "stub.lifetime", productType: .nonConsumable, id: 1, originalID: 1, purchaseDate: tOld, ownershipType: .familyShared
            ))) {}
            try await m.deliverTransaction(.success(.init(
                productID: "stub.lifetime", productType: .nonConsumable, id: 42, originalID: 42, purchaseDate: tNew, revocationDate: Date(), ownershipType: .purchased
            ))) {}
            XCTAssertEqual(m.proAccessState(), .lifetime)

            let restarted = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            XCTAssertEqual(restarted.proAccessState(), .lifetime, "退款本人来源后重启必须仍保留未撤销的家庭共享来源（R3-P1-1）")
        }

        // R3-P2-2: 同进程重建 PurchaseCache 后，同命名空间仍记住已观察到的过期验证时间
        do {
            let (suite, defaults) = makeIsolatedSuite()
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, maxOfflineGracePeriod: 10)
            let cache1 = PurchaseCache(userDefaults: defaults, config: config)
            cache1.setLastValidationTime(Date(timeIntervalSinceNow: -15))
            XCTAssertFalse(cache1.getOfflineProtectionStatus(maxGracePeriod: 10).isProtected)

            let cache2 = PurchaseCache(userDefaults: defaults, config: config)
            XCTAssertFalse(cache2.getOfflineProtectionStatus(maxGracePeriod: 60).isProtected, "同进程重建缓存实例后同命名空间仍不得复活已过期验证时间（R3-P2-2）")
        }

        // R3-P2-4: 恢复负数配置参数清洗回归断言
        do {
            let (suite, defaults) = makeIsolatedSuite()
            defer { defaults.removePersistentDomain(forName: suite) }
            let cfg = StoreKitConfiguration(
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
            XCTAssertEqual(cfg.maxOfflineGracePeriod, 0)
            XCTAssertEqual(cfg.loginCooldownPeriod, 0)
            XCTAssertEqual(cfg.foregroundCheckInterval, 0)
            XCTAssertEqual(cfg.startupValidationInterval, 0)
            XCTAssertEqual(cfg.refundCheckDelay, 0)
            XCTAssertEqual(cfg.foregroundRefundCheckInterval, 0)
            XCTAssertEqual(cfg.proAccessCacheInterval, 0)
            XCTAssertEqual(cfg.storeKitInitDelay, 0)
            let mgr = StoreKitManager(catalog: .stub, config: cfg, purchaseCache: PurchaseCache(userDefaults: defaults, config: cfg))
            mgr.startPeriodicRefundCheck()
        }
    }

    @MainActor
    func testRound4P0AndP1RegressionGuards() async throws {
        // R4-P0-1: 完整快照移除家庭共享来源(1)后，仅余本人(42)；随后 42 退款且 lifetime=false 落盘失败，
        // 重启后不得因残留来源 1 恢复授权
        do {
            let (suite, _) = makeIsolatedSuite()
            let defaults = SelectiveDropDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, maxOfflineGracePeriod: 3600, storeKitInitDelay: 3600)
            let m = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))

            let tOld = Date(timeIntervalSinceNow: -2000)
            let tNew = Date(timeIntervalSinceNow: -100)
            try await m.deliverTransaction(.success(.init(
                productID: "stub.lifetime", productType: .nonConsumable, id: 42, originalID: 42, purchaseDate: tNew, ownershipType: .purchased
            ))) {}
            try await m.deliverTransaction(.success(.init(
                productID: "stub.lifetime", productType: .nonConsumable, id: 1, originalID: 1, purchaseDate: tOld, ownershipType: .familyShared
            ))) {}

            // 权威完整快照仅返回 42，家庭共享 1 已消失
            try await m.refreshEntitlements(from: AsyncStream { c in
                c.yield(.success(.init(
                    productID: "stub.lifetime", productType: .nonConsumable, id: 42, originalID: 42, purchaseDate: tNew, ownershipType: .purchased
                )))
                c.finish()
            })

            // 本人购买 42 退款，但 lifetimeEntitlement=false 落盘失败
            defaults.blockedKeys = [config.lifetimeEntitlementKey]
            do {
                try await m.deliverTransaction(.success(.init(
                    productID: "stub.lifetime", productType: .nonConsumable, id: 42, originalID: 42, purchaseDate: tNew, revocationDate: Date(), ownershipType: .purchased
                ))) {}
                XCTFail("Expected persistence error when lifetimeEntitlement write fails")
            } catch {}
            defaults.blockedKeys = []

            let restarted = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            XCTAssertEqual(restarted.proAccessState(), .none, "完整快照已排除的家庭共享来源不得在后续退款半写入后于重启时复活（R4-P0-1）")
        }

        // R4-P0-2: 分键半写入墓碑（revokedTransactionIDsKey 失败，revokedTransactionMetaKey 成功）：
        // B 不得 finish，且 A 随后提交退款前旧完整快照仍必须拒绝重新授权
        do {
            let (suite, _) = makeIsolatedSuite()
            let defaults = SelectiveDropDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, storeKitInitDelay: 3600)
            let managerA = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            let managerB = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))

            let preRevokeSigned = Date(timeIntervalSinceNow: -100)
            let revokeSigned = Date(timeIntervalSinceNow: -10)
            try await managerB.deliverTransaction(.success(.init(
                productID: "stub.lifetime", productType: .nonConsumable, id: 91, purchaseDate: preRevokeSigned, signedDate: preRevokeSigned
            ))) {}

            defaults.blockedKeys = [config.revokedTransactionIDsKey]
            let finished = LockedBool()
            do {
                try await managerB.deliverTransaction(.success(.init(
                    productID: "stub.lifetime", productType: .nonConsumable, id: 91, purchaseDate: preRevokeSigned, signedDate: revokeSigned, revocationDate: revokeSigned
                ))) {
                    finished.set(true)
                }
                XCTFail("Expected persistence error when revokedTransactionIDsKey write fails")
            } catch {}
            XCTAssertFalse(finished.get(), "revokedTransactionIDsKey 写入失败时不得 finish 退款交易")
            defaults.blockedKeys = []

            try await managerA.refreshEntitlements(from: AsyncStream { c in
                c.yield(.success(.init(
                    productID: "stub.lifetime", productType: .nonConsumable, id: 91, purchaseDate: preRevokeSigned, signedDate: preRevokeSigned
                )))
                c.finish()
            })
            XCTAssertEqual(managerA.proAccessState(), .none, "仅撤销元数据落盘成功也必须阻断另一 manager 迟到完整快照重新授权（R4-P0-2）")
        }

        // R4-新P0: 同命名空间离线订阅 M，A 从缓存恢复处于 .offlineProtected，B 退款 M 后，
        // A 必须立即失去离线授权，且后续无关增量交付也不得把 M 写回缓存
        do {
            let (suite, defaults) = makeIsolatedSuite()
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, maxOfflineGracePeriod: 3600, storeKitInitDelay: 3600)
            let seed = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            try await seed.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 301, originalID: 301,
                purchaseDate: Date(timeIntervalSinceNow: -60), expirationDate: Date(timeIntervalSinceNow: 3600), ownershipType: .purchased
            ))) {}

            let managerA = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            XCTAssertEqual(managerA.proAccessState(), .offlineProtected)
            XCTAssertTrue(managerA.hasValidSubscription())

            let managerB = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            try await managerB.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 301, originalID: 301,
                purchaseDate: Date(timeIntervalSinceNow: -60), expirationDate: Date(timeIntervalSinceNow: 3600),
                revocationDate: Date(), ownershipType: .purchased
            ))) {}
            XCTAssertEqual(managerB.proAccessState(), .subscription(.revoked))
            XCTAssertFalse(managerB.canAccessProFeatures())
            XCTAssertNil(PurchaseCache(userDefaults: defaults, config: config).getLastValidationTime(), "最后一个订阅被撤销后应清理 lastValidationTime")

            XCTAssertEqual(managerA.proAccessState(), .subscription(.revoked), "另一 manager 退款后，A 不得继续凭旧离线订阅证据授权（R4-新P0）")
            XCTAssertFalse(managerA.proAccessState().grantsAccess)
            XCTAssertFalse(managerA.canAccessProFeatures())
            XCTAssertFalse(managerA.hasValidSubscription())

            // A 后续收到另一无关商品交付，不得把已撤销的 stub.month 写回缓存
            try await managerA.deliverTransaction(.success(.init(
                productID: "stub.year", productType: .autoRenewable, id: 302, originalID: 302,
                purchaseDate: Date(), expirationDate: Date(timeIntervalSinceNow: 86400), ownershipType: .purchased
            ))) {}
            let persisted = PurchaseCache(userDefaults: defaults, config: config).getLastValidPurchases()
            XCTAssertEqual(persisted, ["stub.year"], "A 增量提交不得把已被 B 撤销的 stub.month 写回缓存")
        }

        // R4-P1-1: 冷启动后多来源退款（先重启再退款 42 -> 保留家庭共享 1；重复退款 42 -> 仍保留 1；再退款 1 -> 拒绝）
        do {
            let (suite, defaults) = makeIsolatedSuite()
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, storeKitInitDelay: 3600)
            let initial = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            let tOld = Date(timeIntervalSinceNow: -2000)
            let tNew = Date(timeIntervalSinceNow: -100)
            try await initial.deliverTransaction(.success(.init(
                productID: "stub.lifetime", productType: .nonConsumable, id: 42, originalID: 42, purchaseDate: tNew, ownershipType: .purchased
            ))) {}
            try await initial.deliverTransaction(.success(.init(
                productID: "stub.lifetime", productType: .nonConsumable, id: 1, originalID: 1, purchaseDate: tOld, ownershipType: .familyShared
            ))) {}

            // 冷启动：内存 activeEntitlementRecords 为空
            let cold = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            XCTAssertEqual(cold.proAccessState(), .lifetime)

            let refund42 = EntitlementTransaction(
                productID: "stub.lifetime", productType: .nonConsumable, id: 42, originalID: 42,
                purchaseDate: tNew, revocationDate: Date(), ownershipType: .purchased
            )
            try await cold.deliverTransaction(.success(refund42)) {}
            XCTAssertEqual(cold.proAccessState(), .lifetime, "冷启动退款 42 时必须保留同商品未撤销的家庭共享 1（R4-P1-1）")

            // 重复退款 42 仍必须保留家庭共享 1
            try await cold.deliverTransaction(.success(refund42)) {}
            XCTAssertEqual(cold.proAccessState(), .lifetime, "冷启动重复退款 42 仍必须保留家庭共享 1（R4-P1-1）")

            // 再次重启仍保留家庭共享 1
            let restarted = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            XCTAssertEqual(restarted.proAccessState(), .lifetime)

            // 家庭共享 1 也退款后彻底拒绝
            try await restarted.deliverTransaction(.success(.init(
                productID: "stub.lifetime", productType: .nonConsumable, id: 1, originalID: 1,
                purchaseDate: tOld, revocationDate: Date(), ownershipType: .familyShared
            ))) {}
            XCTAssertEqual(restarted.proAccessState(), .none)
        }

        // R4-P1-2: 逐来源组状态收敛——迟到的旧续订撤销不得删除同一 originalID 下的新续订
        do {
            let (suite, defaults) = makeIsolatedSuite()
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, storeKitInitDelay: 3600)
            let m = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))

            let oldPurchase = Date(timeIntervalSinceNow: -7200)
            let oldExpire = Date(timeIntervalSinceNow: -3600)
            let newPurchase = Date(timeIntervalSinceNow: -60)
            let newExpire = Date(timeIntervalSinceNow: 3600)
            try await m.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 200, originalID: 50,
                purchaseDate: newPurchase, signedDate: newPurchase, expirationDate: newExpire, ownershipType: .purchased
            ))) {}
            XCTAssertEqual(m.proAccessState(), .subscription(.subscribed))

            // 组状态中同时包含迟到的旧续订(100)撤销与新续订(200)正常订阅，或仅包含旧续订撤销
            m.applyVerifiedSubscriptionStatusSnapshots([
                .init(
                    productID: "stub.month", id: 100, originalID: 50, ownershipType: .purchased,
                    purchaseDate: oldPurchase, expirationDate: oldExpire, signedDate: oldPurchase,
                    revocationDate: oldPurchase, renewalState: .revoked, willAutoRenew: false,
                    gracePeriodExpirationDate: nil
                )
            ])
            XCTAssertEqual(m.proAccessState(), .subscription(.subscribed), "迟到的旧续订撤销不得删除同一 originalID 下的更新续订（R4-P1-2）")
            XCTAssertTrue(m.canAccessProFeatures())
        }

        // R4-P1-3: 精确持久化回读——(a) 忽略旧退款时元数据写入失败阻止 finish；(b) 正交易版本写入失败阻止 finish 且重投不误跳；
        // (c) 已有旧 lastValidationTime 时新验证时间写入失败阻止 finish
        do {
            let (suite, _) = makeIsolatedSuite()
            let defaults = SelectiveDropDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, maxOfflineGracePeriod: 3600, storeKitInitDelay: 3600)
            let m = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))

            // (b) 正交易版本写入失败阻止 finish，解除阻塞后同交易重投必须重新落盘并 finish
            defaults.blockedKeys = [config.activeTransactionVersionsKey]
            let positiveTx = EntitlementTransaction(
                productID: "stub.month", productType: .autoRenewable, id: 501, originalID: 501,
                purchaseDate: Date(timeIntervalSinceNow: -10), expirationDate: Date(timeIntervalSinceNow: 3600), ownershipType: .purchased
            )
            let firstFinished = LockedBool()
            do {
                try await m.deliverTransaction(.success(positiveTx)) { firstFinished.set(true) }
                XCTFail("Expected persistence error when activeTransactionVersionsKey write fails")
            } catch {}
            XCTAssertFalse(firstFinished.get(), "版本写入失败时不得 finish")

            defaults.blockedKeys = []
            let retryFinished = LockedBool()
            try await m.deliverTransaction(.success(positiveTx)) { retryFinished.set(true) }
            XCTAssertTrue(retryFinished.get(), "版本写入恢复后重投必须成功持久化并 finish")
            XCTAssertEqual(PurchaseCache(userDefaults: defaults, config: config).getActiveSourceVersions().values.first?.id, 501)

            // (a) 忽略旧退款时撤销元数据写入失败阻止 finish
            defaults.blockedKeys = [config.revokedTransactionMetaKey]
            let oldRefundFinished = LockedBool()
            do {
                try await m.deliverTransaction(.success(.init(
                    productID: "stub.month", productType: .autoRenewable, id: 500, originalID: 500,
                    purchaseDate: Date(timeIntervalSinceNow: -1000), expirationDate: Date(timeIntervalSinceNow: -500),
                    revocationDate: Date(timeIntervalSinceNow: -400), ownershipType: .purchased
                ))) { oldRefundFinished.set(true) }
                XCTFail("Expected persistence error when ignored old refund metadata write fails")
            } catch {}
            XCTAssertFalse(oldRefundFinished.get(), "旧退款元数据写入失败时不得 finish（R4-P1-3）")
            defaults.blockedKeys = []

            // (c) 已有旧 lastValidationTime 时，新验证时间写入失败必须阻止 finish
            let staleTime = Date(timeIntervalSinceNow: -600)
            PurchaseCache(userDefaults: defaults, config: config).setLastValidationTime(staleTime)
            defaults.blockedKeys = [config.lastValidationKey]
            let valFailFinished = LockedBool()
            do {
                try await m.deliverTransaction(.success(.init(
                    productID: "stub.year", productType: .autoRenewable, id: 502, originalID: 502,
                    purchaseDate: Date(), expirationDate: Date(timeIntervalSinceNow: 86400), ownershipType: .purchased
                ))) { valFailFinished.set(true) }
                XCTFail("Expected persistence error when new validation time write fails despite stale existing time")
            } catch {}
            XCTAssertFalse(valFailFinished.get(), "旧验证时间存在时本次验证时间写入失败仍必须阻止 finish（R4-P1-3）")
            defaults.blockedKeys = []
        }

        // R4-P1-4: replacement 跟随过程中两个等待者先后取消，零计数泄漏，replacement 空快照不得提交
        do {
            let (suite, defaults) = makeIsolatedSuite()
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, maxOfflineGracePeriod: 3600, storeKitInitDelay: 3600)
            let service = ControlledEntitlementsService()
            let m = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config), storeKitService: service)

            try await m.deliverTransaction(.success(.init(
                productID: "stub.lifetime", productType: .nonConsumable, id: 601, purchaseDate: Date()
            ))) {}
            XCTAssertEqual(m.proAccessState(), .lifetime)

            // 两个静默刷新等待流 0，用确定性等待者计数确认注册完成并断言每一阶段计数（R7 P2）
            let waiter1 = Task { await m.restoreEntitlementsSilently() }
            await service.waitUntilStreamCount(1)
            let waiter2 = Task { await m.restoreEntitlementsSilently() }
            await assertWaitUntil(timeoutSeconds: 2.0, "应有 2 位等待者注册到流 0") { m.activeRefreshWaiterCountForTesting == 2 }
            XCTAssertEqual(m.activeRefreshWaiterCountForTesting, 2)

            // 显式恢复以流 1 取代流 0，waiter1 & waiter2 均转为跟随 replacement（流 1），确定性断言全部 3 位等待者完成迁移
            let restorer = Task { try? await m.restorePurchases() }
            await service.waitUntilStreamCount(2)
            await assertWaitUntil(timeoutSeconds: 2.0, "应有 3 位等待者注册到替代流 1") { m.activeRefreshWaiterCountForTesting == 3 }
            XCTAssertEqual(m.activeRefreshWaiterCountForTesting, 3)

            // 先后取消全部三个等待者（restorer + waiter1 + waiter2）并断言每步计数精确递减
            restorer.cancel()
            await assertWaitUntil(timeoutSeconds: 2.0, "取消 restorer 后应剩余 2 位等待者") { m.activeRefreshWaiterCountForTesting == 2 }
            XCTAssertEqual(m.activeRefreshWaiterCountForTesting, 2)
            waiter1.cancel()
            await assertWaitUntil(timeoutSeconds: 2.0, "取消 waiter1 后应剩余 1 位等待者") { m.activeRefreshWaiterCountForTesting == 1 }
            XCTAssertEqual(m.activeRefreshWaiterCountForTesting, 1)
            waiter2.cancel()
            await assertWaitUntil(timeoutSeconds: 2.0, "取消 waiter2 后应剩余 0 位等待者") { m.activeRefreshWaiterCountForTesting == 0 }
            XCTAssertEqual(m.activeRefreshWaiterCountForTesting, 0)

            // 结束空流 1：所有等待者已取消，空快照绝不得提交清掉 lifetime
            await service.finishStream(at: 1)
            await service.finishStream(at: 0)
            _ = await (restorer.value, waiter1.value, waiter2.value)

            XCTAssertEqual(m.proAccessState(), .lifetime, "replacement 全部等待者先后取消后空快照绝不得提交（R4-P1-4）")
        }

        // R4-P1-5: 已知账单宽限截止时间持久化并在重启后失效，且完整快照重建不丢失宽限截止时间
        do {
            let (suite, defaults) = makeIsolatedSuite()
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, maxOfflineGracePeriod: 3600, storeKitInitDelay: 3600)
            let cache = PurchaseCache(userDefaults: defaults, config: config)
            let m = StoreKitManager(catalog: .stub, config: config, purchaseCache: cache)

            let pastPurchase = Date(timeIntervalSinceNow: -86400 * 30)
            let pastExpiry = Date(timeIntervalSinceNow: -3600)
            try await m.refreshEntitlements(from: AsyncStream { c in
                c.yield(.success(.init(
                    productID: "stub.month", productType: .autoRenewable, id: 701, originalID: 701,
                    purchaseDate: pastPurchase, expirationDate: pastExpiry, ownershipType: .purchased
                )))
                c.finish()
            })
            XCTAssertEqual(m.proAccessState(), .subscription(.subscribed))

            // 组状态报告账单宽限已过期（gracePeriodExpirationDate 在过去），生产收敛路径持久化已知宽限截止时间并立刻失效
            let expiredGraceEnd = Date(timeIntervalSinceNow: -10)
            m.applyVerifiedSubscriptionStatusSnapshots([
                .init(
                    productID: "stub.month", id: 701, originalID: 701, ownershipType: .purchased,
                    purchaseDate: pastPurchase, expirationDate: pastExpiry, signedDate: Date(),
                    revocationDate: nil, renewalState: .inGracePeriod, willAutoRenew: true,
                    gracePeriodExpirationDate: expiredGraceEnd
                )
            ])
            XCTAssertEqual(m.proAccessState(), .none, "账单宽限截止时间已过时必须立即拒绝访问")
            let persistedDeadline = PurchaseCache(userDefaults: defaults, config: config).getKnownGraceDeadlines()[701]
            XCTAssertNotNil(persistedDeadline?.gracePeriodExpirationDate, "生产状态收敛必须将已知宽限截止时间真实落盘（R5 P2-4）")

            // 重启新 manager 并再次提交同一笔过期交易 701 的完整快照：仍必须拒绝，绝不得重新激活为宽限（R5 P1-5）
            let restarted = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            XCTAssertEqual(restarted.proAccessState(), .none, "已知账单宽限截止时间跨重启不得重新获得离线宽限（R4-P1-5）")
            try await restarted.refreshEntitlements(from: AsyncStream { c in
                c.yield(.success(.init(
                    productID: "stub.month", productType: .autoRenewable, id: 701, originalID: 701,
                    purchaseDate: pastPurchase, expirationDate: pastExpiry, ownershipType: .purchased
                )))
                c.finish()
            })
            XCTAssertEqual(restarted.proAccessState(), .none, "后续完整快照再次返回已过宽限截止时间的交易 701 不得重新激活授权（R5 P1-5）")

            // 完整快照重建仍应保留既有未过期宽限截止时间，且即使首次观察时间已超过 10 秒本地上限，
            // 已知的未来宽限截止时间仍必须优先保持授权（R6 P2-4）
            let shortGraceConfig = StoreKitConfiguration(namespace: suite + ".future", maxOfflineGracePeriod: 10, storeKitInitDelay: 3600)
            let futureDefaults = UserDefaults(suiteName: suite + ".future")!
            defer { futureDefaults.removePersistentDomain(forName: suite + ".future") }
            let futureCache = PurchaseCache(userDefaults: futureDefaults, config: shortGraceConfig)
            let pastObserved = Date(timeIntervalSinceNow: -30) // 明确超过 10 秒本地上限
            let futureGraceEnd = Date(timeIntervalSinceNow: 600)
            futureCache.recordKnownGraceDeadlines([
                702: .init(graceObservedAt: pastObserved, gracePeriodExpirationDate: futureGraceEnd, verifiedSignedDate: pastObserved)
            ])
            let m2 = StoreKitManager(catalog: .stub, config: shortGraceConfig, purchaseCache: futureCache)
            try await m2.refreshEntitlements(from: AsyncStream { c in
                c.yield(.success(.init(
                    productID: "stub.month", productType: .autoRenewable, id: 702, originalID: 702,
                    purchaseDate: pastPurchase, expirationDate: pastExpiry, ownershipType: .purchased
                )))
                c.finish()
            })
            let persistedAfterRebuild = PurchaseCache(userDefaults: futureDefaults, config: shortGraceConfig).getKnownGraceDeadlines()[702]
            XCTAssertNotNil(persistedAfterRebuild?.gracePeriodExpirationDate, "完整快照重建不得丢失既有账单宽限截止时间（R4-P1-5）")
            XCTAssertTrue(m2.canAccessProFeatures(), "首次观察已超过 10 秒本地上限但已知宽限截止时间仍在未来时，必须优先以已知截止时间授权（R6 P1-5 / P2-4）")
        }

        // R4-P1-6: 重叠目录在调用 purchase 服务之前即被 purchaseLifetime 拒绝
        do {
            let (suite, defaults) = makeIsolatedSuite()
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, storeKitInitDelay: 3600)
            let overlappingCatalog = PurchaseCatalog(
                subscriptionIDs: [.monthly: "overlap.id"],
                lifetimeIDs: [.lifetime: "overlap.id"]
            )
            let spyService = PurchaseCountingService()
            let m = StoreKitManager(
                catalog: overlappingCatalog,
                config: config,
                purchaseCache: PurchaseCache(userDefaults: defaults, config: config),
                storeKitService: spyService
            )
            do {
                try await m.purchaseLifetime(.lifetime)
                XCTFail("Expected StoreError.productNotFound for overlapping catalog ID")
            } catch StoreError.productNotFound {
                // expected
            }
            XCTAssertEqual(spyService.fetchCallCount, 0, "重叠目录 ID 必须在请求商品与调用购买服务之前即被拒绝（R4-P1-6）")
            XCTAssertEqual(spyService.purchaseCallCount, 0)
        }

        // R4-P2-2: setLastValidationTime 写入失败时，不得重置同命名空间单调时钟已观察到的过期记录
        do {
            let (suite, _) = makeIsolatedSuite()
            let defaults = SelectiveDropDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, maxOfflineGracePeriod: 10)
            let cache = PurchaseCache(userDefaults: defaults, config: config)

            cache.setLastValidationTime(Date(timeIntervalSinceNow: -20))
            XCTAssertFalse(cache.getOfflineProtectionStatus(maxGracePeriod: 10).isProtected)

            // 模拟新验证时间写入失败
            defaults.blockedKeys = [config.lastValidationKey]
            cache.setLastValidationTime(Date())
            defaults.blockedKeys = []

            // 即使后续放宽宽限窗口，原过期记录未被重置，仍不得复活
            XCTAssertFalse(cache.getOfflineProtectionStatus(maxGracePeriod: 3600).isProtected, "验证时间写入失败时不得重置单调时钟过期记录（R4-P2-2）")
        }

        // R4-P2-3: 两个 StoreKitManager 共享同一非线程安全 PromotionalOfferSigning 实例时严格串行
        do {
            let (suite1, defaults1) = makeIsolatedSuite()
            let (suite2, defaults2) = makeIsolatedSuite()
            defer {
                defaults1.removePersistentDomain(forName: suite1)
                defaults2.removePersistentDomain(forName: suite2)
            }
            let sharedSigner = ConcurrencyTrackingSigner()
            let m1 = StoreKitManager(
                catalog: .stub,
                config: StoreKitConfiguration(namespace: suite1, storeKitInitDelay: 3600),
                purchaseCache: PurchaseCache(userDefaults: defaults1, config: StoreKitConfiguration(namespace: suite1, storeKitInitDelay: 3600)),
                promotionalOfferSigner: sharedSigner
            )
            let m2 = StoreKitManager(
                catalog: .stub,
                config: StoreKitConfiguration(namespace: suite2, storeKitInitDelay: 3600),
                purchaseCache: PurchaseCache(userDefaults: defaults2, config: StoreKitConfiguration(namespace: suite2, storeKitInitDelay: 3600)),
                promotionalOfferSigner: sharedSigner
            )

            var tasks: [Task<Void, Error>] = []
            for _ in 0..<4 {
                tasks.append(Task { @MainActor in
                    try await m1.runSerializedWithCurrentSigner { signer in
                        guard let tracker = signer as? ConcurrencyTrackingSigner else { return }
                        try await tracker.simulateWork()
                    }
                })
                tasks.append(Task { @MainActor in
                    try await m2.runSerializedWithCurrentSigner { signer in
                        guard let tracker = signer as? ConcurrencyTrackingSigner else { return }
                        try await tracker.simulateWork()
                    }
                })
            }
            for task in tasks {
                try await task.value
            }

            XCTAssertEqual(sharedSigner.totalCalls, 8)
            XCTAssertEqual(sharedSigner.maxConcurrentCalls, 1, "共享同一签名器实例的两个 manager 必须严格串行调用（R4-P2-3）")
        }
    }

    @MainActor
    func testRound5ArchitecturalRegressionGuards() async throws {
        // R5-P0-1: 跨 manager 旧活跃来源收敛（所有写入均成功）：
        // A 持有本人 42 + 家庭共享 1；B 提交仅含 42 的完整快照，随后退款 42；
        // A 调用 proAccessState() 必须拒绝，且后续无关交付不得把 1 和终身写回缓存
        do {
            let (suite, defaults) = makeIsolatedSuite()
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, storeKitInitDelay: 3600)
            let managerA = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            let managerB = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))

            let tOld = Date(timeIntervalSinceNow: -2000)
            let tNew = Date(timeIntervalSinceNow: -100)
            try await managerA.deliverTransaction(.success(.init(
                productID: "stub.lifetime", productType: .nonConsumable, id: 42, originalID: 42, purchaseDate: tNew, ownershipType: .purchased
            ))) {}
            try await managerA.deliverTransaction(.success(.init(
                productID: "stub.lifetime", productType: .nonConsumable, id: 1, originalID: 1, purchaseDate: tOld, ownershipType: .familyShared
            ))) {}
            XCTAssertEqual(managerA.proAccessState(), .lifetime)

            // B 提交完整快照，仅含本人 42（家庭共享 1 已消失），然后退款 42
            try await managerB.refreshEntitlements(from: AsyncStream { c in
                c.yield(.success(.init(
                    productID: "stub.lifetime", productType: .nonConsumable, id: 42, originalID: 42, purchaseDate: tNew, ownershipType: .purchased
                )))
                c.finish()
            })
            try await managerB.deliverTransaction(.success(.init(
                productID: "stub.lifetime", productType: .nonConsumable, id: 42, originalID: 42, purchaseDate: tNew, revocationDate: Date(), ownershipType: .purchased
            ))) {}
            XCTAssertEqual(managerB.proAccessState(), .none)

            XCTAssertEqual(managerA.proAccessState(), .none, "B 提交更新完整快照排除来源 1 并退款 42 后，A 必须收敛为拒绝（R5-P0-1）")

            // A 后续收到无关月订阅，不得把家庭共享 1 或终身重新写回缓存
            try await managerA.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 901, originalID: 901,
                purchaseDate: Date(), expirationDate: Date(timeIntervalSinceNow: 3600), ownershipType: .purchased
            ))) {}
            let persisted = PurchaseCache(userDefaults: defaults, config: config)
            XCTAssertFalse(persisted.hasLifetimeEntitlement(), "A 增量提交不得将已排除的终身权益重新写回缓存（R5-P0-1）")
            XCTAssertEqual(persisted.getLastValidPurchases(), ["stub.month"])
        }

        // R5-P0-2: 完整空快照核心键写入失败时，不得续写验证时间，且重启后仍必须拒绝（订阅与终身两条路径）
        do {
            let (suite, _) = makeIsolatedSuite()
            let defaults = SelectiveDropDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, maxOfflineGracePeriod: 60, storeKitInitDelay: 3600)
            let cache = PurchaseCache(userDefaults: defaults, config: config)
            let nearlyExpired = Date(timeIntervalSinceNow: -55)
            cache.setLastValidPurchases(["stub.month"])
            cache.setLastValidationTime(nearlyExpired)

            let m = StoreKitManager(catalog: .stub, config: config, purchaseCache: cache)
            defaults.blockedKeys = [config.lastValidPurchasesKey]
            do {
                try await m.refreshEntitlements(from: AsyncStream { $0.finish() })
                XCTFail("Expected persistence error when lastValidPurchasesKey write is blocked")
            } catch {}
            defaults.blockedKeys = []

            let valAfterFail = cache.getLastValidationTime()
            if let valAfterFail {
                XCTAssertLessThan(abs(valAfterFail.timeIntervalSince(nearlyExpired)), 1.0, "完整快照核心键失败时绝不得续写新鲜验证时间（R5-P0-2）")
            }
            let restarted = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            XCTAssertEqual(restarted.proAccessState(), .none, "完整空快照半写入后重启不得由旧订阅键恢复离线授权（R5-P0-2）")

            // 终身路径：完整空快照中仅阻止 lifetimeEntitlement=false 写入，重启后仍须由原子账本拒绝
            let (suiteL, _) = makeIsolatedSuite()
            let defaultsL = SelectiveDropDefaults(suiteName: suiteL)!
            defer { defaultsL.removePersistentDomain(forName: suiteL) }
            let configL = StoreKitConfiguration(namespace: suiteL, storeKitInitDelay: 3600)
            let cacheL = PurchaseCache(userDefaults: defaultsL, config: configL)
            cacheL.setLastValidPurchases(["stub.lifetime"])
            cacheL.setLifetimeEntitlement(true)
            let mL = StoreKitManager(catalog: .stub, config: configL, purchaseCache: cacheL)
            defaultsL.blockedKeys = [configL.lifetimeEntitlementKey]
            do {
                try await mL.refreshEntitlements(from: AsyncStream { $0.finish() })
                XCTFail("Expected persistence error when lifetimeEntitlement=false write is blocked")
            } catch {}
            defaultsL.blockedKeys = []

            let restartedL = StoreKitManager(catalog: .stub, config: configL, purchaseCache: PurchaseCache(userDefaults: defaultsL, config: configL))
            XCTAssertEqual(restartedL.proAccessState(), .none, "完整空快照中 lifetimeEntitlement=false 落盘失败，重启仍须拒绝（R5-P0-2）")
        }

        // R5-P0-3: 分键反向半写入（仅 revokedTransactionIDsKey 成功，revokedTransactionMetaKey + entitlementLedgerKey + lifetimeEntitlementKey 均失败），
        // 0.4.1 旧缓存重启仍必须保守拒绝
        do {
            let (suite, _) = makeIsolatedSuite()
            let defaults = SelectiveDropDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, storeKitInitDelay: 3600)
            defaults.set(["stub.lifetime"], forKey: config.lastValidPurchasesKey)
            defaults.set(true as Any, forKey: config.lifetimeEntitlementKey)

            let m = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            XCTAssertEqual(m.proAccessState(), .lifetime)

            defaults.blockedKeys = [
                config.revokedTransactionMetaKey,
                config.entitlementLedgerKey,
                config.lifetimeEntitlementKey
            ]
            do {
                try await m.deliverTransaction(.success(.init(
                    productID: "stub.lifetime", productType: .nonConsumable, id: 91, purchaseDate: Date(), revocationDate: Date()
                ))) {}
                XCTFail("Expected persistence error")
            } catch {}
            defaults.blockedKeys = []

            let restarted = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            XCTAssertEqual(restarted.proAccessState(), .none, "旧缓存分键反向半写入后重启必须保守拒绝（R5-P0-3）")
        }

        // R5-P0-4: renewalInfo 未验证但 transaction 已验证撤销时，仍必须消费撤销事实
        do {
            let (suite, defaults) = makeIsolatedSuite()
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, storeKitInitDelay: 3600)
            let m = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            let tBuy = Date(timeIntervalSinceNow: -60)
            let tExp = Date(timeIntervalSinceNow: 3600)
            try await m.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 401, originalID: 401,
                purchaseDate: tBuy, signedDate: tBuy, expirationDate: tExp, ownershipType: .purchased
            ))) {}
            XCTAssertEqual(m.proAccessState(), .subscription(.subscribed))

            m.applyVerifiedSubscriptionStatusSnapshots([
                .init(
                    productID: "stub.month", id: 401, originalID: 401, ownershipType: .purchased,
                    purchaseDate: tBuy, expirationDate: tExp, signedDate: Date(),
                    revocationDate: Date(), renewalState: .revoked,
                    renewalInfoVerified: false, willAutoRenew: nil, gracePeriodExpirationDate: nil
                )
            ])
            XCTAssertEqual(m.proAccessState(), .subscription(.revoked), "renewalInfo 未验证不得阻断已验证交易的撤销收敛（R5-P0-4）")
            XCTAssertFalse(m.canAccessProFeatures())
        }

        // R5-P1-1: (a) 冷启动后先正向重投本人 42 再退款 42，仍必须保留同商品的家庭共享订阅 1；
        // (b) 不同 originalID 的独立正来源即使购买日期更早也不得被忽略
        do {
            let (suite, defaults) = makeIsolatedSuite()
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, maxOfflineGracePeriod: 3600, storeKitInitDelay: 3600)
            let seed = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            let tOld = Date(timeIntervalSinceNow: -2000)
            let tNew = Date(timeIntervalSinceNow: -100)
            let tExp = Date(timeIntervalSinceNow: 3600)
            try await seed.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 42, originalID: 42,
                purchaseDate: tNew, expirationDate: tExp, ownershipType: .purchased
            ))) {}
            try await seed.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 1, originalID: 1,
                purchaseDate: tOld, expirationDate: tExp, ownershipType: .familyShared
            ))) {}

            let cold = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            // 先正向重投本人 42
            try await cold.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 42, originalID: 42,
                purchaseDate: tNew, expirationDate: tExp, ownershipType: .purchased
            ))) {}
            // 再退款本人 42：家庭共享 1 仍应保留在离线证据与持久化来源中
            try await cold.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 42, originalID: 42,
                purchaseDate: tNew, expirationDate: tExp, revocationDate: Date(), ownershipType: .purchased
            ))) {}
            XCTAssertTrue(cold.canAccessProFeatures(), "冷启动先正投再退款本人 42 时必须保留同商品家庭共享 1（R5-P1-1）")
            XCTAssertTrue(PurchaseCache(userDefaults: defaults, config: config).getLastValidPurchases().contains("stub.month"))

            // (b) 同一 ownershipKind 下不同 originalID 的较早正交易不得被忽略
            try await cold.deliverTransaction(.success(.init(
                productID: "stub.year", productType: .autoRenewable, id: 801, originalID: 801,
                purchaseDate: tNew, expirationDate: tExp, ownershipType: .familyShared
            ))) {}
            try await cold.deliverTransaction(.success(.init(
                productID: "stub.year", productType: .autoRenewable, id: 802, originalID: 802,
                purchaseDate: tOld, expirationDate: tExp, ownershipType: .familyShared
            ))) {}
            let yearSources = PurchaseCache(userDefaults: defaults, config: config).getActiveSourceVersions().values.filter { $0.productID == "stub.year" }
            XCTAssertEqual(Set(yearSources.compactMap(\.id)), [801, 802], "不同 originalID 的独立正来源即使 purchaseDate 更早也不得被忽略（R5-P1-1）")
        }

        // R5-P1-2 & 新 P2: 迟到旧续订 .inGracePeriod 不得污染新续订 200；同 ID 旧 .expired 不得删除延长后的 200；等时间跨 ID 无排序环
        do {
            let (suite, defaults) = makeIsolatedSuite()
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, storeKitInitDelay: 3600)
            let m = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            let tOld = Date(timeIntervalSinceNow: -7200)
            let tOldExp = Date(timeIntervalSinceNow: -3600)
            let tNew = Date(timeIntervalSinceNow: -60)
            let tExtendedExp = Date(timeIntervalSinceNow: 7200)
            try await m.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 200, originalID: 50,
                purchaseDate: tNew, signedDate: tNew, expirationDate: tExtendedExp, ownershipType: .purchased
            ))) {}

            // 旧续订 100 报告 .inGracePeriod（带过期宽限）不得污染新续订 200
            m.applyVerifiedSubscriptionStatusSnapshots([
                .init(
                    productID: "stub.month", id: 100, originalID: 50, ownershipType: .purchased,
                    purchaseDate: tOld, expirationDate: tOldExp, signedDate: tOld,
                    revocationDate: nil, renewalState: .inGracePeriod, willAutoRenew: true,
                    gracePeriodExpirationDate: Date(timeIntervalSinceNow: -10)
                )
            ])
            XCTAssertEqual(m.proAccessState(), .subscription(.subscribed), "迟到旧续订 .inGracePeriod 不得污染更新续订 200（R5-P1-2）")

            // 同 ID=200 但更早的 expirationDate 报告 .expired 不得删除已延长的 200
            m.applyVerifiedSubscriptionStatusSnapshots([
                .init(
                    productID: "stub.month", id: 200, originalID: 50, ownershipType: .purchased,
                    purchaseDate: tNew, expirationDate: Date(timeIntervalSinceNow: -5), signedDate: tOld,
                    revocationDate: nil, renewalState: .expired, willAutoRenew: false,
                    gracePeriodExpirationDate: nil
                )
            ])
            XCTAssertEqual(m.proAccessState(), .subscription(.subscribed), "同 ID 的更旧 .expired 状态不得删除已延长到期的记录（R5-P1-2）")

            // 独立测试 stub.year（无 stub.month 掩盖）：同时间戳混合跨 ID 候选，且候选 2 到期时间不早于现有记录，
            // 确保候选 2 真实参与跨 ID 比较并在两种排列下得到完全一致的胜出结果、墓碑与持久化来源（R7 P2）
            let tieDate = Date(timeIntervalSinceNow: -1000)
            let futureTieExp = Date(timeIntervalSinceNow: 3600)
            let cSub1 = StoreKitManager.VerifiedSubscriptionStatusSnapshot(
                productID: "stub.year", id: 1, originalID: 99, ownershipType: .purchased,
                purchaseDate: tieDate, expirationDate: futureTieExp, signedDate: tieDate,
                revocationDate: nil, renewalState: .subscribed, willAutoRenew: true, gracePeriodExpirationDate: nil
            )
            let cRev1 = StoreKitManager.VerifiedSubscriptionStatusSnapshot(
                productID: "stub.year", id: 1, originalID: 99, ownershipType: .purchased,
                purchaseDate: tieDate, expirationDate: futureTieExp, signedDate: tieDate,
                revocationDate: tieDate, renewalState: .revoked, willAutoRenew: false, gracePeriodExpirationDate: nil
            )
            let cExp2 = StoreKitManager.VerifiedSubscriptionStatusSnapshot(
                productID: "stub.year", id: 2, originalID: 99, ownershipType: .purchased,
                purchaseDate: tieDate, expirationDate: futureTieExp, signedDate: tieDate,
                revocationDate: nil, renewalState: .expired, willAutoRenew: false, gracePeriodExpirationDate: nil
            )
            var observedGroupStatuses: [RenewalState] = []
            for permutation in [[cSub1, cRev1, cExp2], [cExp2, cRev1, cSub1]] {
                let (sP, dP) = makeIsolatedSuite()
                defer { dP.removePersistentDomain(forName: sP) }
                let cfgP = StoreKitConfiguration(namespace: sP, storeKitInitDelay: 3600)
                let mP = StoreKitManager(catalog: .stub, config: cfgP, purchaseCache: PurchaseCache(userDefaults: dP, config: cfgP))
                try await mP.deliverTransaction(.success(.init(
                    productID: "stub.year", productType: .autoRenewable, id: 1, originalID: 99,
                    purchaseDate: tieDate, signedDate: tieDate, expirationDate: futureTieExp, ownershipType: .purchased
                ))) {}
                mP.applyVerifiedSubscriptionStatusSnapshots(permutation)
                observedGroupStatuses.append(mP.subscriptionGroupStatus)
                XCTAssertFalse(mP.canAccessProFeatures(), "id=1 归并撤销且 id=2 为过期时两种排列均必须拒绝（R7 P2）")
                let cacheP = PurchaseCache(userDefaults: dP, config: cfgP)
                XCTAssertTrue(cacheP.getRevokedTransactionIDs().contains(1))
                XCTAssertTrue(cacheP.getActiveSourceVersions().isEmpty, "两种排列下持久化来源均应已清空")
            }
            XCTAssertEqual(observedGroupStatuses, [.expired, .expired], "跨 ID 全序下 id=2(.expired) 优先于 id=1(.revoked)，两种排列结果必须完全一致（R7 P2）")

            // 同 ID 等时间语义决胜：willAutoRenew=false（保守）在两种输入顺序下均应胜出
            let cRenewTrue = StoreKitManager.VerifiedSubscriptionStatusSnapshot(
                productID: "stub.year", id: 10, originalID: 10, ownershipType: .purchased,
                purchaseDate: tNew, expirationDate: tExtendedExp, signedDate: tNew,
                revocationDate: nil, renewalState: .subscribed, willAutoRenew: true, gracePeriodExpirationDate: nil
            )
            let cRenewFalse = StoreKitManager.VerifiedSubscriptionStatusSnapshot(
                productID: "stub.year", id: 10, originalID: 10, ownershipType: .purchased,
                purchaseDate: tNew, expirationDate: tExtendedExp, signedDate: tNew,
                revocationDate: nil, renewalState: .subscribed, willAutoRenew: false, gracePeriodExpirationDate: nil
            )
            for pair in [[cRenewTrue, cRenewFalse], [cRenewFalse, cRenewTrue]] {
                let (sS, dS) = makeIsolatedSuite()
                defer { dS.removePersistentDomain(forName: sS) }
                let cfgS = StoreKitConfiguration(namespace: sS, storeKitInitDelay: 3600)
                let mS = StoreKitManager(catalog: .stub, config: cfgS, purchaseCache: PurchaseCache(userDefaults: dS, config: cfgS))
                try await mS.deliverTransaction(.success(.init(
                    productID: "stub.year", productType: .autoRenewable, id: 10, originalID: 10,
                    purchaseDate: tNew, signedDate: tNew, expirationDate: tExtendedExp, ownershipType: .purchased
                ))) {}
                mS.applyVerifiedSubscriptionStatusSnapshots(pair)
                XCTAssertEqual(mS.userStatus, .cancelledSubscriber, "同 ID 等时间语义冲突下两种顺序均应确定性收敛为不自动续订（R6 新 P2）")
            }
        }

        // R5-P1-3: 验证时间写失败后，保持故障重投同一交易 502 仍必须阻止 finish，恢复后才允许 finish
        do {
            let (suite, _) = makeIsolatedSuite()
            let defaults = SelectiveDropDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, maxOfflineGracePeriod: 3600, storeKitInitDelay: 3600)
            let cache = PurchaseCache(userDefaults: defaults, config: config)
            cache.setLastValidationTime(Date(timeIntervalSinceNow: -600))

            let m = StoreKitManager(catalog: .stub, config: config, purchaseCache: cache)
            let tx502 = EntitlementTransaction(
                productID: "stub.year", productType: .autoRenewable, id: 502, originalID: 502,
                purchaseDate: Date(), expirationDate: Date(timeIntervalSinceNow: 86400), ownershipType: .purchased
            )
            defaults.blockedKeys = [config.lastValidationKey]

            let fin1 = LockedBool()
            do { try await m.deliverTransaction(.success(tx502)) { fin1.set(true) }; XCTFail("Expected fail 1") } catch {}
            XCTAssertFalse(fin1.get())

            // 保持 lastValidationKey 阻塞，重投完全相同的 502：绝不得经幂等路径 finish
            let fin2 = LockedBool()
            do { try await m.deliverTransaction(.success(tx502)) { fin2.set(true) }; XCTFail("Expected fail 2") } catch {}
            XCTAssertFalse(fin2.get(), "验证时间写失败后重投同一交易在写入恢复前绝不得 finish（R5-P1-3）")

            defaults.blockedKeys = []
            let fin3 = LockedBool()
            try await m.deliverTransaction(.success(tx502)) { fin3.set(true) }
            XCTAssertTrue(fin3.get(), "恢复写入后重投必须成功持久化并 finish（R5-P1-3）")
        }

        // R5-新P1-1: 已处理的历史退款出现在组状态中时，不得使在途权益扫描无声失效
        do {
            let (suite, defaults) = makeIsolatedSuite()
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, storeKitInitDelay: 3600)
            let service = ControlledEntitlementsService()
            let m = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config), storeKitService: service)

            let oldDate = Date(timeIntervalSinceNow: -500)
            try await m.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 777, originalID: 777,
                purchaseDate: oldDate, signedDate: oldDate, revocationDate: oldDate, ownershipType: .purchased
            ))) {}

            // 开启在途刷新流
            let refreshTask = Task { await m.restoreEntitlementsSilently() }
            await service.waitUntilStreamCount(1)

            // 组状态重复报告已处理过的历史退款 777：幂等无变更，不得使在途流失效
            m.applyVerifiedSubscriptionStatusSnapshots([
                .init(
                    productID: "stub.month", id: 777, originalID: 777, ownershipType: .purchased,
                    purchaseDate: oldDate, expirationDate: oldDate, signedDate: oldDate,
                    revocationDate: oldDate, renewalState: .revoked, willAutoRenew: false,
                    gracePeriodExpirationDate: nil
                )
            ])
            await service.finishStream(at: 0)
            await refreshTask.value
            XCTAssertGreaterThanOrEqual(PurchaseCache(userDefaults: defaults, config: config).getSnapshotEpoch(), 1, "幂等历史退款组状态不得使在途权益扫描无声失效（R5-新P1-1 / R6 P1-7）")
        }

        // R5-新P1-2: 同时持有终身 + 月订阅，月订阅退款后必须清理订阅验证时间，同时保留终身授权
        do {
            let (suite, defaults) = makeIsolatedSuite()
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, maxOfflineGracePeriod: 3600, storeKitInitDelay: 3600)
            let cache = PurchaseCache(userDefaults: defaults, config: config)
            let m = StoreKitManager(catalog: .stub, config: config, purchaseCache: cache)

            try await m.deliverTransaction(.success(.init(
                productID: "stub.lifetime", productType: .nonConsumable, id: 1001, originalID: 1001, purchaseDate: Date(), ownershipType: .purchased
            ))) {}
            try await m.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 1002, originalID: 1002,
                purchaseDate: Date(), expirationDate: Date(timeIntervalSinceNow: 3600), ownershipType: .purchased
            ))) {}
            XCTAssertTrue(m.getOfflineProtectionStatus().isProtected)

            try await m.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 1002, originalID: 1002,
                purchaseDate: Date(), expirationDate: Date(timeIntervalSinceNow: 3600), revocationDate: Date(), ownershipType: .purchased
            ))) {}
            XCTAssertEqual(m.proAccessState(), .lifetime)
            XCTAssertNil(cache.getLastValidationTime(), "同时持有终身时最后一个订阅退款仍须清理订阅验证时间（R5-新P1-2）")
            XCTAssertFalse(m.getOfflineProtectionStatus().isProtected)
        }

        // R5-新P1-3 & R6-P1-6: 自定义 PurchaseCacheProtocol（含重新构造新缓存实例 C2 与值类型 struct 缓存）
        // 在重建 manager 后仍保留持久化撤销墓碑防护
        do {
            let ns = "custom." + UUID().uuidString
            let config = StoreKitConfiguration(namespace: ns, storeKitInitDelay: 3600)
            defer {
                let sidecarCfg = StoreKitConfiguration(namespace: ns + ".customDurability")
                for key in [
                    sidecarCfg.revokedTransactionIDsKey, sidecarCfg.revokedTransactionMetaKey,
                    sidecarCfg.activeTransactionVersionsKey, sidecarCfg.snapshotEpochKey,
                    sidecarCfg.namespaceVersionKey, sidecarCfg.knownGraceDeadlinesKey,
                    sidecarCfg.entitlementLedgerKey, sidecarCfg.legacyMigrationCompletedKey,
                    sidecarCfg.migratedLegacyKeysKey
                ] {
                    UserDefaults.standard.removeObject(forKey: key)
                }
            }
            let tBuy = Date(timeIntervalSinceNow: -100)
            do {
                let customCache1 = MinimalCustomPurchaseCache()
                let m1 = StoreKitManager(catalog: .stub, config: config, purchaseCache: customCache1)
                try await m1.deliverTransaction(.success(.init(
                    productID: "stub.lifetime", productType: .nonConsumable, id: 1101, purchaseDate: tBuy, signedDate: tBuy
                ))) {}
                try await m1.deliverTransaction(.success(.init(
                    productID: "stub.lifetime", productType: .nonConsumable, id: 1101, purchaseDate: tBuy, signedDate: Date(), revocationDate: Date()
                ))) {}
                XCTAssertEqual(m1.proAccessState(), .none)
            }

            // C1 已释放，使用全新实例 C2 与值类型 struct 缓存重建 manager，旧正交易 1101 仍必须被拒绝（R6-P1-6）
            let customCache2 = MinimalCustomPurchaseCache()
            let m2 = StoreKitManager(catalog: .stub, config: config, purchaseCache: customCache2)
            try await m2.deliverTransaction(.success(.init(
                productID: "stub.lifetime", productType: .nonConsumable, id: 1101, purchaseDate: tBuy, signedDate: tBuy
            ))) {}
            XCTAssertEqual(m2.proAccessState(), .none, "重建全新自定义缓存实例 C2 后仍必须阻止同 ID 旧正交易复活（R6-P1-6）")

            let valueCache = ValueTypeCustomPurchaseCache()
            let m3 = StoreKitManager(catalog: .stub, config: config, purchaseCache: valueCache)
            try await m3.deliverTransaction(.success(.init(
                productID: "stub.lifetime", productType: .nonConsumable, id: 1101, purchaseDate: tBuy, signedDate: tBuy
            ))) {}
            XCTAssertEqual(m3.proAccessState(), .none, "值类型自定义 PurchaseCacheProtocol 仍必须阻止同 ID 旧正交易复活（R6-P1-6）")
        }

        // R5-P2-2: 写入新验证时间 T2 后回写历史已过期时间戳 T1，单调时钟仍不得复活 T1
        do {
            let (suite, defaults) = makeIsolatedSuite()
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, maxOfflineGracePeriod: 10)
            let cache = PurchaseCache(userDefaults: defaults, config: config)
            let t1 = Date(timeIntervalSinceNow: -20)
            cache.setLastValidationTime(t1)
            XCTAssertFalse(cache.getOfflineProtectionStatus(maxGracePeriod: 10).isProtected)

            // 写入更新的 T2 后，再回写历史 T1
            cache.setLastValidationTime(Date())
            XCTAssertTrue(cache.getOfflineProtectionStatus(maxGracePeriod: 10).isProtected)
            cache.setLastValidationTime(t1)
            XCTAssertFalse(cache.getOfflineProtectionStatus(maxGracePeriod: 3600).isProtected, "写入 T2 后回写历史过期时间戳 T1 不得复活（R5-P2-2）")
        }

        // R5-P2-3: SignerSerializationRegistry 不调用 CustomReflectable.customMirror
        do {
            let (suite, defaults) = makeIsolatedSuite()
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, storeKitInitDelay: 3600)
            let trapSigner = MirrorTrapSigner()
            let m = StoreKitManager(
                catalog: .stub,
                config: config,
                purchaseCache: PurchaseCache(userDefaults: defaults, config: config),
                promotionalOfferSigner: trapSigner
            )
            try await m.runSerializedWithCurrentSigner { _ in }
            XCTAssertFalse(trapSigner.mirrorInvoked, "序列化调度不得经由 Mirror 触发自定义 customMirror（R5-P2-3）")
        }
    }

    @MainActor
    private func assertWaitUntil(
        timeoutSeconds: Double,
        _ message: String,
        file: StaticString = #filePath,
        line: UInt = #line,
        condition: () -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if condition() { return }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(condition(), message, file: file, line: line)
    }

    @MainActor
    func testRound6ThreePillarRegressionGuards() async throws {
        // R6-P0-1: 迟到的跨 manager 完整扫描（A 在 B 空快照前开流采集了家庭共享 1，B 先提交空快照），
        // 使用确定性消费同步点替代固定 sleep，确保 A 确实已消费 1 后再提交 B 的空快照（R7 P2）
        do {
            let (suite, defaults) = makeIsolatedSuite()
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, storeKitInitDelay: 3600)
            let managerA = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            let managerB = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))

            let tOld = Date(timeIntervalSinceNow: -500)
            try await managerA.deliverTransaction(.success(.init(
                productID: "stub.lifetime", productType: .nonConsumable, id: 1, originalID: 1, purchaseDate: tOld, ownershipType: .familyShared
            ))) {}

            let consumedSignal = StreamConsumptionBarrier()
            let gatedStream = GatedSingleItemStream(
                item: .success(.init(
                    productID: "stub.lifetime", productType: .nonConsumable, id: 1, originalID: 1, purchaseDate: tOld, ownershipType: .familyShared
                )),
                barrier: consumedSignal
            )
            let scanA = Task {
                try await managerA.refreshEntitlements(from: gatedStream)
            }
            // 确定性等待 A 已实际拉取并消费家庭共享 1
            await consumedSignal.waitConsumed()

            // B 提交更新的空完整快照，确认来源 1 已消失
            try await managerB.refreshEntitlements(from: AsyncStream { $0.finish() })
            XCTAssertEqual(managerB.proAccessState(), .none)

            // 释放 A 的流结束：必须被命名空间版本门禁拒绝，不得恢复来源 1
            await consumedSignal.releaseFinish()
            do {
                try await scanA.value
                XCTFail("Expected stale cross-manager scan A to throw CancellationError")
            } catch is CancellationError {
                // expected
            }
            XCTAssertEqual(managerA.proAccessState(), .none, "迟到跨 manager 完整扫描绝不得恢复已被更新快照排除的家庭共享 1（R6-P0-1）")
            let restarted = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            XCTAssertEqual(restarted.proAccessState(), .none)
        }

        // R6-P0-2: (a) 同 sourceKey 新续订 200 淘汰另一 manager 的旧交易 100；(b) clearOfflineCache 永不将纪元归零复用
        do {
            let (suite, defaults) = makeIsolatedSuite()
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, maxOfflineGracePeriod: 3600, storeKitInitDelay: 3600)
            let managerA = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            let managerB = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))

            let tOld = Date(timeIntervalSinceNow: -7200)
            let tOldExp = Date(timeIntervalSinceNow: -3600)
            let tNew = Date(timeIntervalSinceNow: -60)
            let tNewExp = Date(timeIntervalSinceNow: 3600)
            // A 持有月订阅 100（originalID=50）处于账单宽限
            try await managerA.refreshEntitlements(from: AsyncStream { c in
                c.yield(.success(.init(
                    productID: "stub.month", productType: .autoRenewable, id: 100, originalID: 50,
                    purchaseDate: tOld, signedDate: tOld, expirationDate: tOldExp, ownershipType: .purchased
                )))
                c.finish()
            })
            XCTAssertTrue(managerA.canAccessProFeatures())

            // B 提交含更新续订 200（同 originalID=50）的完整快照
            try await managerB.refreshEntitlements(from: AsyncStream { c in
                c.yield(.success(.init(
                    productID: "stub.month", productType: .autoRenewable, id: 200, originalID: 50,
                    purchaseDate: tNew, signedDate: tNew, expirationDate: tNewExp, ownershipType: .purchased
                )))
                c.finish()
            })
            // A 同步一次（此时 100 必须已被 200 淘汰）
            _ = managerA.proAccessState()

            // B 收到 200 退款
            try await managerB.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 200, originalID: 50,
                purchaseDate: tNew, signedDate: Date(), expirationDate: tNewExp, revocationDate: Date(), ownershipType: .purchased
            ))) {}
            XCTAssertFalse(managerA.canAccessProFeatures(), "同来源键新续订 200 退款后，A 持有的旧宽限 100 绝不得继续授权（R6-P0-2）")

            // (b) 纪元永不归零复用：A 在 E=1 持有终身；B 清缓存并提交空快照，纪元必须严格单调递增使 A 收敛
            let (s2, d2) = makeIsolatedSuite()
            defer { d2.removePersistentDomain(forName: s2) }
            let cfg2 = StoreKitConfiguration(namespace: s2, storeKitInitDelay: 3600)
            let mA2 = StoreKitManager(catalog: .stub, config: cfg2, purchaseCache: PurchaseCache(userDefaults: d2, config: cfg2))
            let mB2 = StoreKitManager(catalog: .stub, config: cfg2, purchaseCache: PurchaseCache(userDefaults: d2, config: cfg2))
            try await mA2.refreshEntitlements(from: AsyncStream { c in
                c.yield(.success(.init(productID: "stub.lifetime", productType: .nonConsumable, id: 42, originalID: 42, purchaseDate: tNew, ownershipType: .purchased)))
                c.finish()
            })
            XCTAssertEqual(mA2.proAccessState(), .lifetime)
            mB2.clearOfflineCache()
            try await mB2.refreshEntitlements(from: AsyncStream { $0.finish() })
            XCTAssertEqual(mA2.proAccessState(), .none, "clearOfflineCache 后纪元必须单调递增不得归零复用（R6-P0-2）")
        }

        // R6-P0-3: 完整快照仅含 42 但 activeTransactionVersionsKey 写失败（账本已记录只有 42），
        // 随后恢复写入并退款 42，旧分键中的家庭共享 1 不得回流复活终身授权
        do {
            let (suite, _) = makeIsolatedSuite()
            let defaults = SelectiveDropDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, storeKitInitDelay: 3600)
            let m = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            let tOld = Date(timeIntervalSinceNow: -2000)
            let tNew = Date(timeIntervalSinceNow: -100)
            try await m.deliverTransaction(.success(.init(
                productID: "stub.lifetime", productType: .nonConsumable, id: 42, originalID: 42, purchaseDate: tNew, ownershipType: .purchased
            ))) {}
            try await m.deliverTransaction(.success(.init(
                productID: "stub.lifetime", productType: .nonConsumable, id: 1, originalID: 1, purchaseDate: tOld, ownershipType: .familyShared
            ))) {}

            defaults.blockedKeys = [config.activeTransactionVersionsKey]
            do {
                try await m.refreshEntitlements(from: AsyncStream { c in
                    c.yield(.success(.init(
                        productID: "stub.lifetime", productType: .nonConsumable, id: 42, originalID: 42, purchaseDate: tNew, ownershipType: .purchased
                    )))
                    c.finish()
                })
                XCTFail("Expected persistence error when activeTransactionVersionsKey write fails")
            } catch {}
            defaults.blockedKeys = []

            // 退款 42：账本已排除来源 1，旧分键里的 1 不得回流
            try await m.deliverTransaction(.success(.init(
                productID: "stub.lifetime", productType: .nonConsumable, id: 42, originalID: 42, purchaseDate: tNew, revocationDate: Date(), ownershipType: .purchased
            ))) {}
            XCTAssertEqual(m.proAccessState(), .none, "账本已排除的来源 1 绝不得经由旧分键回流复活（R6-P0-3）")
            XCTAssertFalse(PurchaseCache(userDefaults: defaults, config: config).hasLifetimeEntitlement())
        }

        // R6-P0-4: 冷启动恢复月订阅 100（originalID=50），随后收到更新续订 200（同 originalID=50）的退款，
        // 必须淘汰 100 的离线来源并拒绝授权，不得停留在 .offlineProtected
        do {
            let (suite, defaults) = makeIsolatedSuite()
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, maxOfflineGracePeriod: 3600, storeKitInitDelay: 3600)
            let seed = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            let tOld = Date(timeIntervalSinceNow: -2000)
            let tNew = Date(timeIntervalSinceNow: -100)
            let tExp = Date(timeIntervalSinceNow: 3600)
            try await seed.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 100, originalID: 50,
                purchaseDate: tOld, expirationDate: tExp, ownershipType: .purchased
            ))) {}

            let cold = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            XCTAssertEqual(cold.proAccessState(), .offlineProtected)

            try await cold.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 200, originalID: 50,
                purchaseDate: tNew, expirationDate: tExp, revocationDate: Date(), ownershipType: .purchased
            ))) {}
            XCTAssertEqual(cold.proAccessState(), .subscription(.revoked), "同链更新续订 200 退款必须淘汰冷启动离线来源 100（R6-P0-4）")
            XCTAssertFalse(cold.canAccessProFeatures())
            XCTAssertFalse(cold.getOfflineProtectionStatus().isProtected)
        }

        // R6-P1-1: 订阅 502 验证时间写失败后，中间插入无关终身 601 成功交付，
        // 再次投递 502（仍阻塞 lastValidationKey）仍必须抛错且不得 finish
        do {
            let (suite, _) = makeIsolatedSuite()
            let defaults = SelectiveDropDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, maxOfflineGracePeriod: 3600, storeKitInitDelay: 3600)
            let cache = PurchaseCache(userDefaults: defaults, config: config)
            cache.setLastValidationTime(Date(timeIntervalSinceNow: -600))
            let m = StoreKitManager(catalog: .stub, config: config, purchaseCache: cache)

            let tx502 = EntitlementTransaction(
                productID: "stub.year", productType: .autoRenewable, id: 502, originalID: 502,
                purchaseDate: Date(), expirationDate: Date(timeIntervalSinceNow: 86400), ownershipType: .purchased
            )
            defaults.blockedKeys = [config.lastValidationKey]

            let fin1 = LockedBool()
            do { try await m.deliverTransaction(.success(tx502)) { fin1.set(true) }; XCTFail("Expected fail 1") } catch {}
            XCTAssertFalse(fin1.get())

            // 插入无关终身 601 成功交付（不写订阅验证时间）
            let finLifetime = LockedBool()
            try await m.deliverTransaction(.success(.init(
                productID: "stub.lifetime", productType: .nonConsumable, id: 601, originalID: 601, purchaseDate: Date(), ownershipType: .purchased
            ))) { finLifetime.set(true) }
            XCTAssertTrue(finLifetime.get())

            // 保持 lastValidationKey 阻塞重投 502：绝不得因 601 成功而被清除待重试标记并 finish
            let fin2 = LockedBool()
            do { try await m.deliverTransaction(.success(tx502)) { fin2.set(true) }; XCTFail("Expected fail 2") } catch {}
            XCTAssertFalse(fin2.get(), "中间插入无关终身成功交付不得解除订阅 502 未满足的验证时间持久化义务（R6-P1-1）")

            defaults.blockedKeys = []
            let fin3 = LockedBool()
            try await m.deliverTransaction(.success(tx502)) { fin3.set(true) }
            XCTAssertTrue(fin3.get())
        }

        // R6-P1-2: 仅阻塞 entitlementLedgerKey 时，终身购买必须持久化失败且不 finish，防止重启后购买消失
        do {
            let (suite, _) = makeIsolatedSuite()
            let defaults = SelectiveDropDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, storeKitInitDelay: 3600)
            let m = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))

            // 先提交一次空快照写入空账本
            try await m.refreshEntitlements(from: AsyncStream { $0.finish() })

            defaults.blockedKeys = [config.entitlementLedgerKey]
            let fin = LockedBool()
            do {
                try await m.deliverTransaction(.success(.init(
                    productID: "stub.lifetime", productType: .nonConsumable, id: 1201, originalID: 1201, purchaseDate: Date(), ownershipType: .purchased
                ))) { fin.set(true) }
                XCTFail("Expected persistence error when entitlementLedgerKey write is blocked")
            } catch {}
            XCTAssertFalse(fin.get(), "账本写入失败时绝不得 finish 购买交易（R6-P1-2）")
            defaults.blockedKeys = []
        }

        // R6-P1-3: 冷启动后旧续订 .inGracePeriod 与同 ID 旧 .expired 不得污染或删除持久化续订 200
        do {
            let (suite, defaults) = makeIsolatedSuite()
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, maxOfflineGracePeriod: 3600, storeKitInitDelay: 3600)
            let seed = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            let tOld = Date(timeIntervalSinceNow: -7200)
            let tOldExp = Date(timeIntervalSinceNow: -3600)
            let tNew = Date(timeIntervalSinceNow: -60)
            let tExtendedExp = Date(timeIntervalSinceNow: 7200)
            try await seed.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 200, originalID: 50,
                purchaseDate: tNew, signedDate: tNew, expirationDate: tExtendedExp, ownershipType: .purchased
            ))) {}

            // 冷启动（无内存 activeEntitlementRecords）
            let cold = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            XCTAssertEqual(cold.proAccessState(), .offlineProtected)

            // 旧续订 100 返回已过期 .inGracePeriod -> 不得删除 200
            cold.applyVerifiedSubscriptionStatusSnapshots([
                .init(
                    productID: "stub.month", id: 100, originalID: 50, ownershipType: .purchased,
                    purchaseDate: tOld, expirationDate: tOldExp, signedDate: tOld,
                    revocationDate: nil, renewalState: .inGracePeriod, willAutoRenew: true,
                    gracePeriodExpirationDate: Date(timeIntervalSinceNow: -10)
                )
            ])
            XCTAssertTrue(cold.canAccessProFeatures(), "冷启动旧续订 .inGracePeriod 不得污染或删除持久化的更新续订 200（R6-P1-3）")

            // 同 ID=200 但更旧 expirationDate 返回 .expired -> 不得删除已延长的 200
            cold.applyVerifiedSubscriptionStatusSnapshots([
                .init(
                    productID: "stub.month", id: 200, originalID: 50, ownershipType: .purchased,
                    purchaseDate: tNew, expirationDate: Date(timeIntervalSinceNow: -5), signedDate: tOld,
                    revocationDate: nil, renewalState: .expired, willAutoRenew: false,
                    gracePeriodExpirationDate: nil
                )
            ])
            XCTAssertTrue(cold.canAccessProFeatures(), "冷启动同 ID 更旧 .expired 不得删除持久化中更新到期时间的 200（R6-P1-3）")
        }

        // R6-P1-4: (a) 冷启动宽限重投保留已确认的未来宽限；(b) 更旧的 .inGracePeriod 不得覆盖更新的已过期宽限截止时间
        do {
            let (suite, defaults) = makeIsolatedSuite()
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, maxOfflineGracePeriod: 3600, storeKitInitDelay: 3600)
            let seed = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            let pastPurchase = Date(timeIntervalSinceNow: -86400 * 30)
            let pastExpiry = Date(timeIntervalSinceNow: -3600)
            let futureGrace = Date(timeIntervalSinceNow: 600)
            let tSig1 = Date(timeIntervalSinceNow: -100)
            let tSig2 = Date(timeIntervalSinceNow: -10)

            try await seed.refreshEntitlements(from: AsyncStream { c in
                c.yield(.success(.init(
                    productID: "stub.month", productType: .autoRenewable, id: 1401, originalID: 1401,
                    purchaseDate: pastPurchase, signedDate: tSig1, expirationDate: pastExpiry, ownershipType: .purchased
                )))
                c.finish()
            })
            seed.applyVerifiedSubscriptionStatusSnapshots([
                .init(
                    productID: "stub.month", id: 1401, originalID: 1401, ownershipType: .purchased,
                    purchaseDate: pastPurchase, expirationDate: pastExpiry, signedDate: tSig1,
                    revocationDate: nil, renewalState: .inGracePeriod, willAutoRenew: true,
                    gracePeriodExpirationDate: futureGrace
                )
            ])

            // (a) 重启后同交易 1401 经交易监听重投：已知未来宽限有效，不得按普通过期删除
            let cold = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            try await cold.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 1401, originalID: 1401,
                purchaseDate: pastPurchase, signedDate: tSig1, expirationDate: pastExpiry, ownershipType: .purchased
            ))) {}
            XCTAssertTrue(cold.canAccessProFeatures(), "冷启动宽限重投应核验持久化宽限证据并保留未过期宽限（R6-P1-4 反例 A）")

            // (b) 更新签名时间 tSig2 确认宽限已过期；随后旧签名时间 tSig1 的未来宽限再次到达，不得覆盖已过期截止时间
            cold.applyVerifiedSubscriptionStatusSnapshots([
                .init(
                    productID: "stub.month", id: 1401, originalID: 1401, ownershipType: .purchased,
                    purchaseDate: pastPurchase, expirationDate: pastExpiry, signedDate: tSig2,
                    revocationDate: nil, renewalState: .inGracePeriod, willAutoRenew: true,
                    gracePeriodExpirationDate: Date(timeIntervalSinceNow: -5)
                )
            ])
            XCTAssertFalse(cold.canAccessProFeatures())

            cold.applyVerifiedSubscriptionStatusSnapshots([
                .init(
                    productID: "stub.month", id: 1401, originalID: 1401, ownershipType: .purchased,
                    purchaseDate: pastPurchase, expirationDate: pastExpiry, signedDate: tSig1,
                    revocationDate: nil, renewalState: .inGracePeriod, willAutoRenew: true,
                    gracePeriodExpirationDate: Date(timeIntervalSinceNow: 3600)
                )
            ])
            try await cold.refreshEntitlements(from: AsyncStream { c in
                c.yield(.success(.init(
                    productID: "stub.month", productType: .autoRenewable, id: 1401, originalID: 1401,
                    purchaseDate: pastPurchase, signedDate: tSig1, expirationDate: pastExpiry, ownershipType: .purchased
                )))
                c.finish()
            })
            XCTAssertFalse(cold.canAccessProFeatures(), "旧签名版本的宽限状态绝不得覆盖更新版本的已过期宽限截止时间（R6-P1-4 反例 B）")
        }

        // R6-P1-5: 跨 manager 增量合并：A 与 B 均从空初始化；B 交付终身 42；A 交付月订阅 -> 两者均须保留
        do {
            let (suite, defaults) = makeIsolatedSuite()
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, maxOfflineGracePeriod: 3600, storeKitInitDelay: 3600)
            let managerA = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            let managerB = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))

            try await managerB.deliverTransaction(.success(.init(
                productID: "stub.lifetime", productType: .nonConsumable, id: 42, originalID: 42, purchaseDate: Date(), ownershipType: .purchased
            ))) {}
            try await managerA.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 43, originalID: 43,
                purchaseDate: Date(), expirationDate: Date(timeIntervalSinceNow: 3600), ownershipType: .purchased
            ))) {}

            let restarted = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            XCTAssertEqual(restarted.proAccessState(), .lifetime, "A 增量提交月订阅绝不得覆盖 B 刚写入的独立终身权益（R6-P1-5）")
            XCTAssertTrue(restarted.purchasedProductIDs.contains("stub.lifetime"))
            XCTAssertTrue(restarted.purchasedProductIDs.contains("stub.month"))
        }

        // R6-P1-7: 有效订阅 -> 完整空快照后，getOfflineProtectionStatus 必须报告 false 且清理验证时间
        do {
            let (suite, defaults) = makeIsolatedSuite()
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, maxOfflineGracePeriod: 3600, storeKitInitDelay: 3600)
            let cache = PurchaseCache(userDefaults: defaults, config: config)
            let m = StoreKitManager(catalog: .stub, config: config, purchaseCache: cache)

            try await m.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 1701, originalID: 1701,
                purchaseDate: Date(), expirationDate: Date(timeIntervalSinceNow: 3600), ownershipType: .purchased
            ))) {}
            XCTAssertTrue(m.getOfflineProtectionStatus().isProtected)

            try await m.refreshEntitlements(from: AsyncStream { $0.finish() })
            XCTAssertFalse(m.getOfflineProtectionStatus().isProtected, "有效订阅经完整空快照清空后不得继续报告离线保护（R6-P1-7）")
            XCTAssertNil(cache.getLastValidationTime())
        }

        // R6-P1-8: 前台生产路径在扫描被并发变更退役时必须自动跟随新扫描，且挂起期间可释放析构
        do {
            let (suite, defaults) = makeIsolatedSuite()
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, foregroundCheckInterval: 0, foregroundRefundCheckInterval: 0, storeKitInitDelay: 3600)
            let service = ControlledEntitlementsService()
            let m = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config), storeKitService: service)

            let fgTask = Task { await m.handleAppWillEnterForeground() }
            await service.waitUntilStreamCount(1)

            // 并发增量交付退役流 0：前台路径必须跟随并自动发起流 1
            try await m.deliverTransaction(.success(.init(
                productID: "stub.lifetime", productType: .nonConsumable, id: 1801, originalID: 1801, purchaseDate: Date(), ownershipType: .purchased
            ))) {}
            await service.waitUntilStreamCount(2)
            await service.finishStream(at: 1)
            await service.finishStream(at: 0)
            await fgTask.value
            let totalStreams = await service.streamCallCount()
            XCTAssertEqual(totalStreams, 2, "前台路径在扫描被替代时必须完整跟随重新采集（R6-P1-8）")

            // 挂起期间释放外部引用必须立即析构
            let (sDeinit, dDeinit) = makeIsolatedSuite()
            defer { dDeinit.removePersistentDomain(forName: sDeinit) }
            let cfgDeinit = StoreKitConfiguration(namespace: sDeinit, foregroundCheckInterval: 0, foregroundRefundCheckInterval: 0, storeKitInitDelay: 3600)
            let svcDeinit = ControlledEntitlementsService()
            weak var weakMgr: StoreKitManager?
            var mgr: StoreKitManager? = StoreKitManager(catalog: .stub, config: cfgDeinit, purchaseCache: PurchaseCache(userDefaults: dDeinit, config: cfgDeinit), storeKitService: svcDeinit)
            weakMgr = mgr
            let suspendedFg = StoreKitManager.triggerForegroundRefreshTask(for: mgr!)
            await svcDeinit.waitUntilStreamCount(1)
            mgr = nil
            await assertWaitUntil(timeoutSeconds: 1.0, "前台刷新挂起在流期间释放外部引用必须立即析构（R6-P2-4）") { weakMgr == nil }
            XCTAssertNil(weakMgr, "前台刷新挂起在流期间释放外部引用必须立即析构（R6-P2-4）")
            suspendedFg.cancel()
        }
    }

    @MainActor
    func testRound7SurgicalRegressionGuards() async throws {
        // R7-P0-1: A 连续提交两次完整快照（epoch/version 均为 2），B clearOfflineCache 后再提交完整空快照，
        // 纪元与命名空间版本必须严格大于 2（绝不回退复用到 2），A 必须收敛为 .none
        do {
            let (suite, defaults) = makeIsolatedSuite()
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, storeKitInitDelay: 3600)
            let mA = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            let mB = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            let tBuy = Date(timeIntervalSinceNow: -100)

            for _ in 0..<2 {
                try await mA.refreshEntitlements(from: AsyncStream { c in
                    c.yield(.success(.init(productID: "stub.lifetime", productType: .nonConsumable, id: 42, originalID: 42, purchaseDate: tBuy, ownershipType: .purchased)))
                    c.finish()
                })
            }
            XCTAssertEqual(mA.proAccessState(), .lifetime)

            mB.clearOfflineCache()
            try await mB.refreshEntitlements(from: AsyncStream { $0.finish() })
            let cache = PurchaseCache(userDefaults: defaults, config: config)
            XCTAssertGreaterThan(cache.getRawSnapshotEpoch(), 2, "重置后再提交完整快照，原始纪元键必须严格大于重置前的 2（R7-P0-1 / R8-P2-3）")
            XCTAssertGreaterThan(cache.getRawNamespaceVersion(), 2, "重置后再提交完整快照，原始命名空间版本键必须严格大于重置前的 2（R7-P0-1 / R8-P2-3）")
            XCTAssertGreaterThan(cache.getSnapshotEpoch(), 2)
            XCTAssertGreaterThan(cache.getNamespaceVersion(), 2)
            XCTAssertEqual(mA.proAccessState(), .none, "A 必须识别到跨重置的新完整空快照并收敛为拒绝（R7-P0-1）")
        }

        // R7-P0-2: 反向写入失败：完整快照仅返回 42，仅阻止 entitlementLedgerKey（来源分键已更新为只有 42，旧账本仍含 42+1）；
        // 恢复写入后退款 42，旧账本里的 1 不得回流复活终身授权
        do {
            let (suite, _) = makeIsolatedSuite()
            let defaults = SelectiveDropDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, storeKitInitDelay: 3600)
            let m = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            let tOld = Date(timeIntervalSinceNow: -2000)
            let tNew = Date(timeIntervalSinceNow: -100)

            try await m.deliverTransaction(.success(.init(
                productID: "stub.lifetime", productType: .nonConsumable, id: 42, originalID: 42, purchaseDate: tNew, ownershipType: .purchased
            ))) {}
            try await m.deliverTransaction(.success(.init(
                productID: "stub.lifetime", productType: .nonConsumable, id: 1, originalID: 1, purchaseDate: tOld, ownershipType: .familyShared
            ))) {}

            defaults.blockedKeys = [config.entitlementLedgerKey]
            do {
                try await m.refreshEntitlements(from: AsyncStream { c in
                    c.yield(.success(.init(
                        productID: "stub.lifetime", productType: .nonConsumable, id: 42, originalID: 42, purchaseDate: tNew, ownershipType: .purchased
                    )))
                    c.finish()
                })
                XCTFail("Expected persistence error when entitlementLedgerKey fails")
            } catch {}
            defaults.blockedKeys = []

            try await m.deliverTransaction(.success(.init(
                productID: "stub.lifetime", productType: .nonConsumable, id: 42, originalID: 42, purchaseDate: tNew, revocationDate: Date(), ownershipType: .purchased
            ))) {}
            XCTAssertEqual(m.proAccessState(), .none, "账本写失败而来源分键已排除来源 1 时，随后退款 42 不得从旧账本回流来源 1（R7-P0-2）")
        }

        // R7-P0-3: 冷启动恢复同所有权两条独立交易链（链 50: id=100 @ T1，链 60: id=300 @ T3）；
        // 收到链 50 的更新续订 200 @ T2（100 < 200 < 300）退款后，再退款 300 -> 100 已被淘汰，必须拒绝
        do {
            let (suite, defaults) = makeIsolatedSuite()
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, maxOfflineGracePeriod: 3600, storeKitInitDelay: 3600)
            let seed = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            let t1 = Date(timeIntervalSinceNow: -3000)
            let t2 = Date(timeIntervalSinceNow: -2000)
            let t3 = Date(timeIntervalSinceNow: -1000)
            let tExp = Date(timeIntervalSinceNow: 3600)

            try await seed.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 100, originalID: 50, purchaseDate: t1, expirationDate: tExp, ownershipType: .familyShared
            ))) {}
            try await seed.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 300, originalID: 60, purchaseDate: t3, expirationDate: tExp, ownershipType: .familyShared
            ))) {}

            let cold = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            // 退款链 50 的更新续订 200（T2 < T3）：不得被无关链 60 的 300 误判为旧交易而跳过删除链 50 的 100
            try await cold.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 200, originalID: 50, purchaseDate: t2, expirationDate: tExp, revocationDate: Date(), ownershipType: .familyShared
            ))) {}
            XCTAssertTrue(cold.canAccessProFeatures(), "链 60 的 300 仍应有效")

            // 随后退款链 60 的 300 -> 两条链均已失效，100 绝不得残留在离线来源中
            try await cold.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 300, originalID: 60, purchaseDate: t3, expirationDate: tExp, revocationDate: Date(), ownershipType: .familyShared
            ))) {}
            XCTAssertFalse(cold.canAccessProFeatures(), "链 50 的 100 应已被 200 淘汰，300 退款后绝不得返回 .offlineProtected（R7-P0-3）")
        }

        // R7-P0-4: 共享同一自定义缓存与命名空间的 A、B：A 交付终身；B 提交完整空快照 -> A 必须收敛为拒绝
        do {
            let ns = "custom.r7p04." + UUID().uuidString
            let config = StoreKitConfiguration(namespace: ns, storeKitInitDelay: 3600)
            defer {
                let sidecarCfg = StoreKitConfiguration(namespace: ns + ".customDurability")
                for key in [
                    sidecarCfg.revokedTransactionIDsKey, sidecarCfg.revokedTransactionMetaKey,
                    sidecarCfg.activeTransactionVersionsKey, sidecarCfg.snapshotEpochKey,
                    sidecarCfg.namespaceVersionKey, sidecarCfg.knownGraceDeadlinesKey,
                    sidecarCfg.entitlementLedgerKey, sidecarCfg.legacyMigrationCompletedKey,
                    sidecarCfg.migratedLegacyKeysKey
                ] {
                    UserDefaults.standard.removeObject(forKey: key)
                }
            }
            let sharedCustom = MinimalCustomPurchaseCache()
            let mA = StoreKitManager(catalog: .stub, config: config, purchaseCache: sharedCustom)
            let mB = StoreKitManager(catalog: .stub, config: config, purchaseCache: sharedCustom)

            try await mA.deliverTransaction(.success(.init(
                productID: "stub.lifetime", productType: .nonConsumable, id: 42, originalID: 42, purchaseDate: Date(), ownershipType: .purchased
            ))) {}
            XCTAssertEqual(mA.proAccessState(), .lifetime)

            try await mB.refreshEntitlements(from: AsyncStream { $0.finish() })
            XCTAssertEqual(mB.proAccessState(), .none)
            XCTAssertEqual(mA.proAccessState(), .none, "共享自定义缓存下 B 提交完整空快照后，A 必须收敛为拒绝（R7-P0-4）")
        }

        // R7-P0-5 & R8-P2-1: 真实生产异步组状态查询（updateSubscriptionGroupStatus）在 (1) 商品代次变更、
        // (2) 并发扫描取消、(3) 已提交版本漂移三种真实挂起交错下，已验证退款均必须独立收敛且不得丢弃
        for scenario in 0..<3 {
            let (suite, defaults) = makeIsolatedSuite()
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, storeKitInitDelay: 3600)
            let service = ControlledEntitlementsService()
            let m = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config), storeKitService: service)
            let tBuy = Date(timeIntervalSinceNow: -60)
            let tExp = Date(timeIntervalSinceNow: 3600)

            try await m.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 401, originalID: 401,
                purchaseDate: tBuy, signedDate: tBuy, expirationDate: tExp, ownershipType: .purchased
            ))) {}

            let fetchGate = DeterministicAsyncGate()
            m.testGroupStatusGroupsOverride = ["groupA"]
            m.testGroupStatusFetcherOverride = { _ in
                await fetchGate.enterAndWait()
                return StoreKitManager.GroupStatusFetchResult(
                    snapshots: [
                        .init(
                            productID: "stub.month", id: 401, originalID: 401, ownershipType: .purchased,
                            purchaseDate: tBuy, expirationDate: tExp, signedDate: Date(),
                            revocationDate: Date(), renewalState: .revoked,
                            renewalInfoVerified: false, willAutoRenew: nil, gracePeriodExpirationDate: nil
                        )
                    ],
                    winBackOfferIDs: []
                )
            }

            // 经真实生产异步入口发起组状态查询并在 fetch 处挂起
            let statusTask = Task { await m.updateSubscriptionGroupStatus() }
            await fetchGate.waitEntered()

            switch scenario {
            case 0:
                // 场景 1: 并发 reloadProducts 推进 productsLoadGeneration
                try? await m.reloadProducts()
            case 1:
                // 场景 2: 并发静默扫描启动并取消
                let t = Task { await m.restoreEntitlementsSilently() }
                await service.waitUntilStreamCount(1)
                t.cancel()
                await service.finishStream(at: 0)
                await t.value
            default:
                // 场景 3: 另一无关提交推进 committedEntitlementRevision
                try await m.deliverTransaction(.success(.init(
                    productID: "stub.year", productType: .autoRenewable, id: 402, originalID: 402,
                    purchaseDate: Date(), signedDate: Date(), expirationDate: tExp, ownershipType: .purchased
                ))) {}
            }

            await fetchGate.release()
            await statusTask.value
            XCTAssertFalse(m.purchasedProductIDs.contains("stub.month"), "场景 \(scenario) 生产异步交错下已验证退款 401 绝不得被门禁丢弃（R7-P0-5 / R8-P2-1）")
            let verifyCache = PurchaseCache(userDefaults: defaults, config: config)
            XCTAssertTrue(verifyCache.getRawRevokedTransactionIDs().contains(401))
            if scenario != 2 {
                XCTAssertEqual(m.subscriptionGroupStatus, .revoked, "场景 \(scenario) 撤销最后一个活跃订阅后组状态必须同步收敛为 .revoked（R8-P1-5）")
            }
        }

        // R7-P1-1: 同 ID 延长到期在 B 提交后，A 的旧内存记录被淘汰且增量提交不得反向覆盖 B 的新版本
        do {
            let (suite, defaults) = makeIsolatedSuite()
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, maxOfflineGracePeriod: 3600, storeKitInitDelay: 3600)
            let mA = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            let mB = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            let tBuy = Date(timeIntervalSinceNow: -100)
            let oldExp = Date(timeIntervalSinceNow: 600)
            let extendedExp = Date(timeIntervalSinceNow: 86400)

            try await mA.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 200, originalID: 50,
                purchaseDate: tBuy, signedDate: tBuy, expirationDate: oldExp, ownershipType: .purchased
            ))) {}
            try await mB.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 200, originalID: 50,
                purchaseDate: tBuy, signedDate: Date(), expirationDate: extendedExp, ownershipType: .purchased
            ))) {}
            // A 交付无关终身，不得把旧的 oldExp 写回覆盖 B 的 extendedExp
            try await mA.deliverTransaction(.success(.init(
                productID: "stub.lifetime", productType: .nonConsumable, id: 999, originalID: 999, purchaseDate: Date(), ownershipType: .purchased
            ))) {}
            let verifyCache = PurchaseCache(userDefaults: defaults, config: config)
            let rawMonth = verifyCache.getRawActiveSourceVersions().values.first(where: { $0.productID == "stub.month" })
            let ledgerMonth = verifyCache.getEntitlementLedger()?.sources.values.first(where: { $0.productID == "stub.month" })
            XCTAssertNotNil(rawMonth?.expirationDate)
            XCTAssertNotNil(ledgerMonth?.expirationDate)
            if let exp = rawMonth?.expirationDate, let lexp = ledgerMonth?.expirationDate {
                XCTAssertLessThan(abs(exp.timeIntervalSince(extendedExp)), 0.001, "原始来源分键必须保留 B 同 ID 延长后的版本（R7-P1-1 / R8-P2-3）")
                XCTAssertLessThan(abs(lexp.timeIntervalSince(extendedExp)), 0.001, "账本来源集合必须保留 B 同 ID 延长后的版本（R7-P1-1 / R8-P2-3）")
            }
        }

        // R7-P1-2: 同 ID 退款 S1 -> 更新完整正快照 S2 解除撤销 -> 旧退款 S1 重投，不得重新写入墓碑杀死 S2
        do {
            let (suite, defaults) = makeIsolatedSuite()
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, storeKitInitDelay: 3600)
            let m = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            let tBuy = Date(timeIntervalSinceNow: -200)
            let tS1 = Date(timeIntervalSinceNow: -100)
            let tS2 = Date(timeIntervalSinceNow: -10)

            try await m.deliverTransaction(.success(.init(
                productID: "stub.lifetime", productType: .nonConsumable, id: 888, originalID: 888,
                purchaseDate: tBuy, signedDate: tS1, revocationDate: tS1, ownershipType: .purchased
            ))) {}
            try await m.refreshEntitlements(from: AsyncStream { c in
                c.yield(.success(.init(
                    productID: "stub.lifetime", productType: .nonConsumable, id: 888, originalID: 888,
                    purchaseDate: tBuy, signedDate: tS2, ownershipType: .purchased
                )))
                c.finish()
            })
            XCTAssertEqual(m.proAccessState(), .lifetime)

            // 迟到的旧退款 S1 重投：必须被忽略且不得重新插入撤销墓碑
            try await m.deliverTransaction(.success(.init(
                productID: "stub.lifetime", productType: .nonConsumable, id: 888, originalID: 888,
                purchaseDate: tBuy, signedDate: tS1, revocationDate: tS1, ownershipType: .purchased
            ))) {}
            XCTAssertEqual(m.proAccessState(), .lifetime, "同 ID 过时退款 S1 重投不得重新插入墓碑杀死更新正快照 S2（R7-P1-2）")
            XCTAssertFalse(PurchaseCache(userDefaults: defaults, config: config).getRevokedTransactionIDs().contains(888))
        }

        // R7-P1-3: 负交易（isUpgraded=true）写入失败后保持故障重投，绝不得提前返回并 finish
        do {
            let (suite, _) = makeIsolatedSuite()
            let defaults = SelectiveDropDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, maxOfflineGracePeriod: 3600, storeKitInitDelay: 3600)
            let m = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            let tBuy = Date(timeIntervalSinceNow: -60)
            let tExp = Date(timeIntervalSinceNow: 3600)
            try await m.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 1301, originalID: 1301,
                purchaseDate: tBuy, expirationDate: tExp, ownershipType: .purchased
            ))) {}

            let upgradeTx = EntitlementTransaction(
                productID: "stub.month", productType: .autoRenewable, id: 1301, originalID: 1301,
                purchaseDate: tBuy, expirationDate: tExp, isUpgraded: true, ownershipType: .purchased
            )
            defaults.blockedKeys = [config.lastValidPurchasesKey]
            let fin1 = LockedBool()
            do { try await m.deliverTransaction(.success(upgradeTx)) { fin1.set(true) }; XCTFail("Expected fail 1") } catch {}
            XCTAssertFalse(fin1.get())

            let fin2 = LockedBool()
            do { try await m.deliverTransaction(.success(upgradeTx)) { fin2.set(true) }; XCTFail("Expected fail 2") } catch {}
            XCTAssertFalse(fin2.get(), "负交易写失败后保持故障重投绝不得提前 finish（R7-P1-3）")

            defaults.blockedKeys = []
            let fin3 = LockedBool()
            try await m.deliverTransaction(.success(upgradeTx)) { fin3.set(true) }
            XCTAssertTrue(fin3.get())
        }

        // R7-P1-4: 部分扫描（含未验证条目）绝不得因待持久化义务而续写全局验证时间
        do {
            let (suite, _) = makeIsolatedSuite()
            let defaults = SelectiveDropDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, maxOfflineGracePeriod: 3600, storeKitInitDelay: 3600)
            let cache = PurchaseCache(userDefaults: defaults, config: config)
            let oldVal = Date(timeIntervalSinceNow: -1000)
            cache.setLastValidationTime(oldVal)
            let m = StoreKitManager(catalog: .stub, config: config, purchaseCache: cache)
            let tx502 = EntitlementTransaction(
                productID: "stub.year", productType: .autoRenewable, id: 502, originalID: 502,
                purchaseDate: Date(), expirationDate: Date(timeIntervalSinceNow: 86400), ownershipType: .purchased
            )
            defaults.blockedKeys = [config.lastValidationKey]
            do { try await m.deliverTransaction(.success(tx502)) {}; XCTFail("Expected fail") } catch {}
            defaults.blockedKeys = []

            // 部分扫描（502 + 未验证失败）：绝不得借 forceValidationWriteFromPending 续写验证时间
            do {
                try await m.refreshEntitlements(from: AsyncStream { c in
                    c.yield(.success(tx502))
                    c.yield(.failure(StoreError.failedVerification))
                    c.finish()
                })
                XCTFail("Expected failedVerification")
            } catch StoreError.failedVerification {}

            let afterPartial = cache.getLastValidationTime()
            XCTAssertNotNil(afterPartial)
            if let afterPartial {
                XCTAssertLessThan(abs(afterPartial.timeIntervalSince(oldVal)), 1.0, "部分验证失败扫描绝不得续写全局验证时间（R7-P1-4）")
            }
        }

        // R7-P1-5: 账本验证时间参与重启恢复：旧订阅已过宽限，新交易写了分键时间但账本写失败，重启仍须拒绝
        do {
            let (suite, _) = makeIsolatedSuite()
            let defaults = SelectiveDropDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, maxOfflineGracePeriod: 60, storeKitInitDelay: 3600)
            let cache = PurchaseCache(userDefaults: defaults, config: config)
            let m = StoreKitManager(catalog: .stub, config: config, purchaseCache: cache)
            let tBuy = Date(timeIntervalSinceNow: -200)
            try await m.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 1501, originalID: 1501,
                purchaseDate: tBuy, expirationDate: Date(timeIntervalSinceNow: 3600), ownershipType: .purchased
            ))) {}
            // 将账本与分键的时间都设为已过期
            cache.setLastValidationTime(Date(timeIntervalSinceNow: -120))

            // 仅阻止 entitlementLedgerKey，交付同商品新交易写入新鲜分键时间
            defaults.blockedKeys = [config.entitlementLedgerKey]
            do {
                try await m.deliverTransaction(.success(.init(
                    productID: "stub.month", productType: .autoRenewable, id: 1502, originalID: 1501,
                    purchaseDate: Date(), expirationDate: Date(timeIntervalSinceNow: 7200), ownershipType: .purchased
                ))) {}
                XCTFail("Expected ledger persistence failure")
            } catch {}
            defaults.blockedKeys = []

            let restarted = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            XCTAssertEqual(restarted.proAccessState(), .none, "账本写入失败时，未提交的新分键验证时间不得延长旧账本来源的离线授权（R7-P1-5）")
        }

        // R7-P1-6 & R7-P1-7: (a) 同 tx.signedDate 下更新的 renewalInfo.signedDate 延长宽限胜出；
        // (b) 宽限自然到期时 userStatus 同步收敛为 .expiredSubscriber
        do {
            let (suite, defaults) = makeIsolatedSuite()
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, maxOfflineGracePeriod: 3600, storeKitInitDelay: 3600)
            let m = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            let pastPurchase = Date(timeIntervalSinceNow: -86400 * 30)
            let pastExpiry = Date(timeIntervalSinceNow: -3600)
            let txSigned = Date(timeIntervalSinceNow: -500)
            let renewalSigned1 = Date(timeIntervalSinceNow: -100)
            let renewalSigned2 = Date(timeIntervalSinceNow: -10)

            try await m.refreshEntitlements(from: AsyncStream { c in
                c.yield(.success(.init(
                    productID: "stub.month", productType: .autoRenewable, id: 1601, originalID: 1601,
                    purchaseDate: pastPurchase, signedDate: txSigned, expirationDate: pastExpiry, ownershipType: .purchased
                )))
                c.finish()
            })

            // 先收到 renewalSigned1 的较早宽限，再收到同 tx.signedDate 但更新 renewalSigned2 的延长宽限
            let earlierGrace = Date(timeIntervalSinceNow: 120)
            let extendedGrace = Date(timeIntervalSinceNow: 1200)
            m.applyVerifiedSubscriptionStatusSnapshots([
                .init(
                    productID: "stub.month", id: 1601, originalID: 1601, ownershipType: .purchased,
                    purchaseDate: pastPurchase, expirationDate: pastExpiry, signedDate: txSigned,
                    revocationDate: nil, renewalState: .inGracePeriod, renewalInfoVerified: true,
                    renewalInfoSignedDate: renewalSigned1, willAutoRenew: true, gracePeriodExpirationDate: earlierGrace
                )
            ])
            m.applyVerifiedSubscriptionStatusSnapshots([
                .init(
                    productID: "stub.month", id: 1601, originalID: 1601, ownershipType: .purchased,
                    purchaseDate: pastPurchase, expirationDate: pastExpiry, signedDate: txSigned,
                    revocationDate: nil, renewalState: .inGracePeriod, renewalInfoVerified: true,
                    renewalInfoSignedDate: renewalSigned2, willAutoRenew: true, gracePeriodExpirationDate: extendedGrace
                )
            ])
            let savedGrace = PurchaseCache(userDefaults: defaults, config: config).getKnownGraceDeadlines()[1601]?.gracePeriodExpirationDate
            XCTAssertNotNil(savedGrace)
            if let savedGrace {
                XCTAssertLessThan(abs(savedGrace.timeIntervalSince(extendedGrace)), 1.0, "同 tx.signedDate 下更新的 renewalInfo.signedDate 延长宽限必须胜出（R7-P1-6）")
            }

            // (b) 另一实例或存储更新已知宽限截止时间为过去，调用 proAccessState() 时同步阶段必须同时收敛 userStatus
            PurchaseCache(userDefaults: defaults, config: config).recordKnownGraceDeadlines([
                1601: .init(graceObservedAt: pastPurchase, gracePeriodExpirationDate: Date(timeIntervalSinceNow: -5), verifiedSignedDate: Date())
            ])
            XCTAssertEqual(m.proAccessState(), .none)
            XCTAssertEqual(m.userStatus, .expiredSubscriber, "宽限自然到期在共享同步删除最后记录后，userStatus 必须同步收敛为 .expiredSubscriber（R7-P1-7）")
        }

        // R7-P1-8 & R7-P1-9 & R8-P2-2: 确定性同步点验证 (a) 注册前取消窗口不泄漏等待者；
        // (b) 替代扫描 B 在原等待者 A 恢复迁移前已被取消并结束，A 必须确定性发起第 3 条流并完成提交
        do {
            // (a) R7-P1-8 & R9-P2-2: 分别覆盖注册前取消与注册等待意图后/attach 前同步取消回收
            let (sPre, dPre) = makeIsolatedSuite()
            defer { dPre.removePersistentDomain(forName: sPre) }
            let cfgPre = StoreKitConfiguration(namespace: sPre, foregroundCheckInterval: 0, foregroundRefundCheckInterval: 0, storeKitInitDelay: 3600)
            let svcPre = ControlledEntitlementsService()
            let mPre = StoreKitManager(catalog: .stub, config: cfgPre, purchaseCache: PurchaseCache(userDefaults: dPre, config: cfgPre), storeKitService: svcPre)
            let preAttachGate = DeterministicAsyncGate()
            mPre.testBeforeSharedRefreshAttachHook = {
                await preAttachGate.enterAndWait()
            }
            let cancelledBeforeAttach = Task { await mPre.handleAppWillEnterForeground() }
            await preAttachGate.waitEntered()
            cancelledBeforeAttach.cancel()
            await preAttachGate.release()
            await cancelledBeforeAttach.value
            let preStreamCount = await svcPre.streamCallCount()
            XCTAssertEqual(preStreamCount, 0, "注册前已取消的等待者绝不得开启新流或泄漏活跃刷新（R7-P1-8 / R8-P2-2）")
            XCTAssertEqual(mPre.activeRefreshWaiterCountForTesting, 0)

            // 注册等待意图后、attach 前发生取消：必须同步撤销等待意图并清空活跃刷新（R9-P2-2 / R10-P2-1）
            mPre.testBeforeSharedRefreshAttachHook = nil
            let postIntentTaskBox = LockedTaskBox()
            mPre.testAfterSharedRefreshIntentBeforeAttachHook = {
                postIntentTaskBox.cancel()
            }
            let postIntentCancelTask = Task { await mPre.handleAppWillEnterForeground() }
            postIntentTaskBox.set(postIntentCancelTask)
            await awaitTaskWithTimeout(
                postIntentCancelTask,
                timeoutSeconds: 2.0,
                message: "注册等待意图后、attach 前取消不得无限挂起（R10-P2-1）"
            ) {
                postIntentCancelTask.cancel()
                await svcPre.finishAllStreams()
            }
            mPre.testAfterSharedRefreshIntentBeforeAttachHook = nil
            await assertWaitUntil(timeoutSeconds: 1.0, "注册等待意图后、attach 前取消必须同步回收活跃刷新（R9-P2-2）") {
                mPre.activeRefreshWaiterCountForTesting == 0
            }

            // (b) R7-P1-9 & R9-P2-2: 确定性等待替代 worker finish(with:) 完成后再释放 A 迁移，精确命中 completedResultSnapshot 路径并发起第 3 条流
            let (suite, defaults) = makeIsolatedSuite()
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, foregroundCheckInterval: 0, foregroundRefundCheckInterval: 0, storeKitInitDelay: 3600)
            let service = ControlledEntitlementsService()
            let m = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config), storeKitService: service)

            let followGate = DeterministicAsyncGate()
            let finishedWorkers = LockedInt()
            m.testBeforeSharedRefreshFollowHook = {
                await followGate.enterAndWait()
            }
            m.testOnSharedRefreshWorkerFinished = {
                finishedWorkers.inc()
            }

            let fgWaiter = Task { await m.handleAppWillEnterForeground() }
            await service.waitUntilStreamCount(1)

            // 显式恢复 B 开启流 1 取代流 0，A 在进入 follow 迁移前被确定性暂停在 followGate
            let restoreB = Task { try? await m.restorePurchases() }
            await service.waitUntilStreamCount(2)
            await followGate.waitEntered()

            // 在 A 尚未附着到流 1 之前，取消 B 并结束流 0/流 1，并确定性等待两条 worker 均完成 finish(with:)
            restoreB.cancel()
            await service.finishStream(at: 1)
            await service.finishStream(at: 0)
            await awaitTaskWithTimeout(
                restoreB,
                timeoutSeconds: 2.0,
                message: "取消 B 后 restoreB 必须在有界时间内返回（R10-P2-1）"
            ) {
                await followGate.release()
                await service.finishAllStreams()
            }
            await assertWaitUntil(timeoutSeconds: 1.0, "必须等待流 0 与替代流 1 的 worker 全部完成 finish(with:)（R9-P2-2）") {
                finishedWorkers.get() >= 2 && m.activeRefreshWaiterCountForTesting == 0
            }

            // 释放 A 继续迁移：A 命中 completedResultSnapshot(.failure(CancellationError))，确定性发起第 3 条流并完成提交
            m.testBeforeSharedRefreshFollowHook = nil
            await followGate.release()
            await service.waitUntilStreamCount(3)
            let countBeforeFinish = await service.streamCallCount()
            XCTAssertEqual(countBeforeFinish, 3, "替代扫描提前取消后 A 必须确定性发起第 3 条流（R7-P1-9 / R9-P2-2）")
            await service.finishStream(at: 2)
            await awaitTaskWithTimeout(
                fgWaiter,
                timeoutSeconds: 2.0,
                message: "第 3 条流结束后 fgWaiter 必须在有界时间内完成（R10-P2-1）"
            ) {
                await followGate.release()
                await service.finishAllStreams()
            }
            await service.finishAllStreams()
            let cache = PurchaseCache(userDefaults: defaults, config: config)
            XCTAssertEqual(cache.getRawSnapshotEpoch(), 1, "第 3 条流完成后原始纪元键必须精确为 1（R7-P1-9 / R8-P2-2）")
            XCTAssertEqual(cache.getRawNamespaceVersion(), 1)
        }
    }

    @MainActor
    func testRound8UnifiedArchitectureRegressionGuards() async throws {
        // R8-P0-1: 跨实例增量删除独立链：A 持有同商品链 50(100) 与链 60(300)，B 冷启动退款链 50(200) 仅删 100 保留 300，
        // 随后 A 退款 300 时绝不得把已被 B 删除的 100 重新持久化复活
        do {
            let (suite, defaults) = makeIsolatedSuite()
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, maxOfflineGracePeriod: 3600, storeKitInitDelay: 3600)
            let mA = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            let tOld = Date(timeIntervalSinceNow: -2000)
            let tMid = Date(timeIntervalSinceNow: -1000)
            let tNew = Date(timeIntervalSinceNow: -100)
            let tExp = Date(timeIntervalSinceNow: 86400)

            try await mA.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 100, originalID: 50,
                purchaseDate: tOld, signedDate: tOld, expirationDate: tExp, ownershipType: .purchased
            ))) {}
            try await mA.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 300, originalID: 60,
                purchaseDate: tMid, signedDate: tMid, expirationDate: tExp, ownershipType: .purchased
            ))) {}

            // B 冷启动并收到链 50 更新续订 200 的退款：删除来源 100，保留 300
            let mB = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            try await mB.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 200, originalID: 50,
                purchaseDate: tNew, signedDate: tNew, expirationDate: tExp, revocationDate: Date(), ownershipType: .purchased
            ))) {}

            // A 收到链 60 交易 300 的退款：两条链均已失效，绝不得复活 100
            try await mA.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 300, originalID: 60,
                purchaseDate: tMid, signedDate: Date(), expirationDate: tExp, revocationDate: Date(), ownershipType: .purchased
            ))) {}
            XCTAssertFalse(mA.canAccessProFeatures(), "两条交易链均已失效，A 绝不得把已被 B 删除的链 50(100) 复活（R8-P0-1）")
            XCTAssertEqual(mA.proAccessState(), .subscription(.revoked))
            let verifyCache = PurchaseCache(userDefaults: defaults, config: config)
            XCTAssertTrue(verifyCache.getRawActiveSourceVersions().isEmpty)
            XCTAssertTrue(verifyCache.getEntitlementLedger()?.sources.isEmpty ?? false)
            let restarted = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            XCTAssertEqual(restarted.proAccessState(), .none)
        }

        // R8-P0-2: 同链 100 -> refund(200) -> replay(100)（同实例与重启后均必须拒绝 100）
        do {
            let (suite, defaults) = makeIsolatedSuite()
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, maxOfflineGracePeriod: 3600, storeKitInitDelay: 3600)
            let m = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            let t1 = Date(timeIntervalSinceNow: -2000)
            let t2 = Date(timeIntervalSinceNow: -100)
            let tExp = Date(timeIntervalSinceNow: 86400)
            let tx100 = EntitlementTransaction(
                productID: "stub.month", productType: .autoRenewable, id: 100, originalID: 50,
                purchaseDate: t1, signedDate: t1, expirationDate: tExp, ownershipType: .purchased
            )
            try await m.deliverTransaction(.success(tx100)) {}
            try await m.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 200, originalID: 50,
                purchaseDate: t2, signedDate: t2, expirationDate: tExp, revocationDate: Date(), ownershipType: .purchased
            ))) {}
            XCTAssertFalse(m.canAccessProFeatures())

            // 同实例重放旧正交易 100：必须被链负版本水位线拒绝
            try await m.deliverTransaction(.success(tx100)) {}
            XCTAssertFalse(m.canAccessProFeatures(), "同链更新退款 200 后重放旧正交易 100 必须被拒绝（R8-P0-2）")

            // 校验原始水位线键与账本水位线均已持久化
            let cache = PurchaseCache(userDefaults: defaults, config: config)
            XCTAssertEqual(cache.getRawChainNegativeWatermarks()["stub.month|1|50"]?.id, 200)
            XCTAssertEqual(cache.getEntitlementLedger()?.chainNegativeWatermarks["stub.month|1|50"]?.id, 200)

            // 重启后重放 100（甚至经完整快照）同样必须拒绝
            let cold = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            try await cold.deliverTransaction(.success(tx100)) {}
            XCTAssertFalse(cold.canAccessProFeatures(), "重启后重放已被同链 200 退款取代的 100 仍必须被拒绝（R8-P0-2）")
        }

        // R8-P0-3: (a) 双实例双向分键失败（仅阻止账本写入，版本未推进）后 A 退款 42 仍必须淘汰内存中的 1；
        // (b) A 未提交成功的完整快照记录不得预占目标纪元以躲过 B 的空快照淘汰
        do {
            // (a)
            let (suite, _) = makeIsolatedSuite()
            let defaults = SelectiveDropDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, storeKitInitDelay: 3600)
            let mA = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            let mB = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            let tOld = Date(timeIntervalSinceNow: -2000)
            let tNew = Date(timeIntervalSinceNow: -100)

            try await mA.deliverTransaction(.success(.init(
                productID: "stub.lifetime", productType: .nonConsumable, id: 42, originalID: 42, purchaseDate: tNew, ownershipType: .purchased
            ))) {}
            try await mA.deliverTransaction(.success(.init(
                productID: "stub.lifetime", productType: .nonConsumable, id: 1, originalID: 1, purchaseDate: tOld, ownershipType: .familyShared
            ))) {}

            defaults.blockedKeys = [config.entitlementLedgerKey]
            do {
                try await mB.refreshEntitlements(from: AsyncStream { c in
                    c.yield(.success(.init(
                        productID: "stub.lifetime", productType: .nonConsumable, id: 42, originalID: 42, purchaseDate: tNew, ownershipType: .purchased
                    )))
                    c.finish()
                })
                XCTFail("Expected ledger write failure")
            } catch {}
            defaults.blockedKeys = []

            // A 收到 42 退款：即使 B 未推进版本号，对称来源交集已排除 1，A 必须同步淘汰内存中的 1
            try await mA.deliverTransaction(.success(.init(
                productID: "stub.lifetime", productType: .nonConsumable, id: 42, originalID: 42, purchaseDate: tNew, revocationDate: Date(), ownershipType: .purchased
            ))) {}
            XCTAssertEqual(mA.proAccessState(), .none, "双实例分键失败后 A 退款 42 绝不得将已排除的家庭共享 1 写回复活（R8-P0-3）")
            let verifyCache = PurchaseCache(userDefaults: defaults, config: config)
            XCTAssertTrue(verifyCache.getRawActiveSourceVersions().isEmpty)
            XCTAssertTrue(verifyCache.getEntitlementLedger()?.sources.isEmpty ?? false)

            // (b) A 完整快照失败（未提交）-> B 提交相同目标纪元的空快照 -> A 必须淘汰未提交记录
            let (s2, _) = makeIsolatedSuite()
            let d2 = SelectiveDropDefaults(suiteName: s2)!
            defer { d2.removePersistentDomain(forName: s2) }
            let cfg2 = StoreKitConfiguration(namespace: s2, storeKitInitDelay: 3600)
            let mA2 = StoreKitManager(catalog: .stub, config: cfg2, purchaseCache: PurchaseCache(userDefaults: d2, config: cfg2))
            let mB2 = StoreKitManager(catalog: .stub, config: cfg2, purchaseCache: PurchaseCache(userDefaults: d2, config: cfg2))
            d2.blockedKeys = [cfg2.entitlementLedgerKey]
            do {
                try await mA2.refreshEntitlements(from: AsyncStream { c in
                    c.yield(.success(.init(
                        productID: "stub.lifetime", productType: .nonConsumable, id: 42, originalID: 42, purchaseDate: tNew, ownershipType: .purchased
                    )))
                    c.finish()
                })
                XCTFail("Expected fail")
            } catch {}
            d2.blockedKeys = []
            try await mB2.refreshEntitlements(from: AsyncStream { $0.finish() })
            XCTAssertEqual(mA2.proAccessState(), .none, "A 未提交成功的完整快照记录不得预占目标纪元以躲过 B 的空快照淘汰（R8-P0-3）")
        }

        // R8-P0-4: 重置期间阻止 namespaceVersionKey 写入仍必须拒绝重置前启动的旧扫描；且直接调用 clearAllCache 必须推进原始版本键
        do {
            let (suite, _) = makeIsolatedSuite()
            let defaults = SelectiveDropDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, storeKitInitDelay: 3600)
            let mA = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            let mB = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            let tBuy = Date(timeIntervalSinceNow: -100)

            for _ in 0..<2 {
                try await mA.refreshEntitlements(from: AsyncStream { c in
                    c.yield(.success(.init(productID: "stub.lifetime", productType: .nonConsumable, id: 42, originalID: 42, purchaseDate: tBuy, ownershipType: .purchased)))
                    c.finish()
                })
            }
            let barrier = StreamConsumptionBarrier()
            let gated = GatedSingleItemStream(
                item: .success(.init(productID: "stub.lifetime", productType: .nonConsumable, id: 42, originalID: 42, purchaseDate: tBuy, ownershipType: .purchased)),
                barrier: barrier
            )
            let preResetScan = Task { try await mA.refreshEntitlements(from: gated) }
            await barrier.waitConsumed()

            defaults.blockedKeys = [config.namespaceVersionKey]
            mB.clearOfflineCache()
            defaults.blockedKeys = []

            await barrier.releaseFinish()
            do {
                try await preResetScan.value
                XCTFail("Expected pre-reset scan to be rejected even when namespaceVersionKey write failed during reset")
            } catch is CancellationError {}
            XCTAssertEqual(mA.proAccessState(), .none, "重置期间 namespaceVersionKey 写失败仍不得放行重置前扫描（R8-P0-4）")

            // 直接调用公开 PurchaseCache.clearAllCache() 也必须推进原始版本键并淘汰存活 manager 记录
            try await mA.deliverTransaction(.success(.init(
                productID: "stub.lifetime", productType: .nonConsumable, id: 43, originalID: 43, purchaseDate: Date(), ownershipType: .purchased
            ))) {}
            let cache = PurchaseCache(userDefaults: defaults, config: config)
            let epBefore = cache.getRawSnapshotEpoch()
            let nsBefore = cache.getRawNamespaceVersion()
            cache.clearAllCache()
            XCTAssertGreaterThan(cache.getRawSnapshotEpoch(), epBefore)
            XCTAssertGreaterThan(cache.getRawNamespaceVersion(), nsBefore)
            XCTAssertEqual(mA.proAccessState(), .none)
        }

        // R8-P0-5: 多订阅组后台元数据刷新中，第 1 组已返回已验证退款 401、第 2 组挂起期间被合并任务取消且替代查询失败，
        // 401 的退款绝不得被取消逻辑丢弃
        do {
            let (suite, defaults) = makeIsolatedSuite()
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, maxOfflineGracePeriod: 3600, storeKitInitDelay: 3600)
            let m = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            let tBuy = Date(timeIntervalSinceNow: -100)
            let tExp = Date(timeIntervalSinceNow: 3600)

            let group2Gate = DeterministicAsyncGate()
            let callCounter = LockedInt()
            m.testGroupStatusGroupsOverride = ["g1", "g2"]
            m.testGroupStatusFetcherOverride = { groupID in
                let call = callCounter.get()
                if call == 0 {
                    if groupID == "g1" {
                        return StoreKitManager.GroupStatusFetchResult(
                            snapshots: [
                                .init(
                                    productID: "stub.month", id: 401, originalID: 401, ownershipType: .purchased,
                                    purchaseDate: tBuy, expirationDate: tExp, signedDate: Date(),
                                    revocationDate: Date(), renewalState: .revoked,
                                    renewalInfoVerified: false, willAutoRenew: nil, gracePeriodExpirationDate: nil
                                )
                            ],
                            winBackOfferIDs: []
                        )
                    } else {
                        callCounter.inc()
                        await group2Gate.enterAndWait()
                        throw CancellationError()
                    }
                } else {
                    // 替代后台刷新查询失败
                    throw StoreError.networkError
                }
            }

            // 首次交付 401 触发后台刷新：g1 返回退款 401，g2 挂起
            try await m.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 401, originalID: 401,
                purchaseDate: tBuy, signedDate: tBuy, expirationDate: tExp, ownershipType: .purchased
            ))) {}
            await group2Gate.waitEntered()

            // 在 g2 仍然挂起期间直接断言 g1 的已验证退款 401 已被即时消费（R9-P2-1）
            XCTAssertFalse(m.purchasedProductIDs.contains("stub.month"), "第 2 组仍挂起期间，第 1 组已取得的退款 401 必须已即时生效（R9-P2-1）")
            XCTAssertTrue(PurchaseCache(userDefaults: defaults, config: config).getRawRevokedTransactionIDs().contains(401))

            // 交付无关商品触发新的 schedulePostDeliveryMetadataRefresh() 取消原后台任务
            try await m.deliverTransaction(.success(.init(
                productID: "stub.year", productType: .autoRenewable, id: 402, originalID: 402,
                purchaseDate: Date(), signedDate: Date(), expirationDate: tExp, ownershipType: .purchased
            ))) {}
            await group2Gate.release()

            XCTAssertFalse(m.purchasedProductIDs.contains("stub.month"), "后台任务合并取消绝不得丢弃已取得的已验证退款 401（R8-P0-5）")
            XCTAssertTrue(PurchaseCache(userDefaults: defaults, config: config).getRawRevokedTransactionIDs().contains(401))
        }

        // R8-P0-6: 存活实例 B 在账本验证时间过期而 A 的新交易仅更新原始时间键（账本写失败）时，
        // B 的 proAccessState() 与 getOfflineProtectionStatus() 必须立即拒绝，且后续部分扫描不得将未提交 T1 写入新账本
        do {
            let (suite, _) = makeIsolatedSuite()
            let defaults = SelectiveDropDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, maxOfflineGracePeriod: 60, storeKitInitDelay: 3600)
            let cache = PurchaseCache(userDefaults: defaults, config: config)
            let mA = StoreKitManager(catalog: .stub, config: config, purchaseCache: cache)
            let tBuy = Date(timeIntervalSinceNow: -200)
            try await mA.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 1501, originalID: 1501,
                purchaseDate: tBuy, expirationDate: Date(timeIntervalSinceNow: 3600), ownershipType: .purchased
            ))) {}
            let mB = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            XCTAssertEqual(mB.proAccessState(), .offlineProtected)

            // 令账本与分键时间同步过期为 T0
            let expiredT0 = Date(timeIntervalSinceNow: -120)
            cache.setLastValidationTime(expiredT0)

            // A 交付同链新交易 1502，仅阻止账本写入 -> 原始验证时间键变为 T1，账本仍为 T0
            defaults.blockedKeys = [config.entitlementLedgerKey]
            do {
                try await mA.deliverTransaction(.success(.init(
                    productID: "stub.month", productType: .autoRenewable, id: 1502, originalID: 1501,
                    purchaseDate: Date(), expirationDate: Date(timeIntervalSinceNow: 7200), ownershipType: .purchased
                ))) {}
                XCTFail("Expected ledger write failure")
            } catch {}
            defaults.blockedKeys = []

            XCTAssertEqual(mB.proAccessState(), .none, "存活实例 B 必须受账本验证时间约束，不得使用未提交的 T1 延长离线访问（R8-P0-6）")
            XCTAssertFalse(mB.getOfflineProtectionStatus().isProtected)

            // 后续部分扫描不得把未提交的原始 T1 吸收进新账本
            do {
                try await mB.refreshEntitlements(from: AsyncStream { c in
                    c.yield(.success(.init(
                        productID: "stub.year", productType: .autoRenewable, id: 1599, originalID: 1599,
                        purchaseDate: Date(), expirationDate: Date(timeIntervalSinceNow: 3600), ownershipType: .purchased
                    )))
                    c.yield(.failure(StoreError.failedVerification))
                    c.finish()
                })
                XCTFail("Expected failedVerification")
            } catch StoreError.failedVerification {}
            let ledgerVal = cache.getEntitlementLedger()?.lastSubscriptionValidationTime
            XCTAssertNotNil(ledgerVal)
            if let ledgerVal {
                XCTAssertLessThan(abs(ledgerVal.timeIntervalSince(expiredT0)), 0.01, "部分扫描绝不得吸收未提交的原始 T1 到正式账本（R8-P0-6）")
            }
        }

        // R8-P0-7: 双实例宽限截止时间 D1 vs 更新续订签名的更早 D2：A 的无关增量提交绝不得用 D1 覆盖 D2，
        // 且完整快照重建不得用交易自身 signedDate 污染宽限验证签名版本
        do {
            let (suite, defaults) = makeIsolatedSuite()
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, maxOfflineGracePeriod: 3600, storeKitInitDelay: 3600)
            let mA = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            let mB = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            let pastPurchase = Date(timeIntervalSinceNow: -86400 * 30)
            let pastExpiry = Date(timeIntervalSinceNow: -3600)
            let txSigned = Date(timeIntervalSinceNow: -500)
            let renewalSigned1 = Date(timeIntervalSinceNow: -100)
            let renewalSigned2 = Date(timeIntervalSinceNow: -10)
            let d1 = Date(timeIntervalSinceNow: 7200)
            let d2 = Date(timeIntervalSinceNow: 300) // now < d2 < d1

            try await mA.refreshEntitlements(from: AsyncStream { c in
                c.yield(.success(.init(
                    productID: "stub.month", productType: .autoRenewable, id: 1601, originalID: 1601,
                    purchaseDate: pastPurchase, signedDate: txSigned, expirationDate: pastExpiry, ownershipType: .purchased
                )))
                c.finish()
            })
            mA.applyVerifiedSubscriptionStatusSnapshots([
                .init(
                    productID: "stub.month", id: 1601, originalID: 1601, ownershipType: .purchased,
                    purchaseDate: pastPurchase, expirationDate: pastExpiry, signedDate: txSigned,
                    revocationDate: nil, renewalState: .inGracePeriod, renewalInfoVerified: true,
                    renewalInfoSignedDate: renewalSigned1, willAutoRenew: true, gracePeriodExpirationDate: d1
                )
            ])

            // B 收到更新续订签名 renewalSigned2，宽限缩短为更早的 d2
            mB.applyVerifiedSubscriptionStatusSnapshots([
                .init(
                    productID: "stub.month", id: 1601, originalID: 1601, ownershipType: .purchased,
                    purchaseDate: pastPurchase, expirationDate: pastExpiry, signedDate: txSigned,
                    revocationDate: nil, renewalState: .inGracePeriod, renewalInfoVerified: true,
                    renewalInfoSignedDate: renewalSigned2, willAutoRenew: true, gracePeriodExpirationDate: d2
                )
            ])

            // A 执行无关终身增量交付，绝不得把旧 D1 写回覆盖 B 的 D2
            try await mA.deliverTransaction(.success(.init(
                productID: "stub.lifetime", productType: .nonConsumable, id: 1699, originalID: 1699, purchaseDate: Date(), ownershipType: .purchased
            ))) {}

            let cache = PurchaseCache(userDefaults: defaults, config: config)
            let rawSrc = try XCTUnwrap(cache.getRawActiveSourceVersions()["stub.month|1|1601"])
            let ledgerSrc = try XCTUnwrap(cache.getEntitlementLedger()?.sources["stub.month|1|1601"])
            let knownGrace = try XCTUnwrap(cache.getKnownGraceDeadlines()[1601])
            let rEnd = try XCTUnwrap(rawSrc.gracePeriodExpirationDate)
            let lEnd = try XCTUnwrap(ledgerSrc.gracePeriodExpirationDate)
            let vSig = try XCTUnwrap(knownGrace.verifiedSignedDate)
            let srcSig = try XCTUnwrap(rawSrc.graceVerifiedSignedDate)
            let ledgerSrcSig = try XCTUnwrap(ledgerSrc.graceVerifiedSignedDate)
            XCTAssertLessThan(abs(rEnd.timeIntervalSince(d2)), 0.01, "A 的无关交付绝不得用 D1 覆盖原始来源中的 D2（R8-P0-7）")
            XCTAssertLessThan(abs(lEnd.timeIntervalSince(d2)), 0.01, "A 的无关交付绝不得用 D1 覆盖账本来源中的 D2（R8-P0-7）")
            XCTAssertLessThan(abs(vSig.timeIntervalSince(renewalSigned2)), 0.01, "knownGraceDeadlines 必须保留 renewalSigned2（R8-P0-7 / R9-P2-3）")
            XCTAssertLessThan(abs(srcSig.timeIntervalSince(renewalSigned2)), 0.01, "PersistedSourceVersion 必须保留 renewalSigned2（R8-P0-7 / R9-P2-3）")
            XCTAssertLessThan(abs(ledgerSrcSig.timeIntervalSince(renewalSigned2)), 0.01)

            // 完整快照重建时，不得用交易自身 txSigned 覆盖已验证的 renewalSigned2
            let newerTxSigned = Date(timeIntervalSinceNow: -1)
            try await mA.refreshEntitlements(from: AsyncStream { c in
                c.yield(.success(.init(
                    productID: "stub.month", productType: .autoRenewable, id: 1601, originalID: 1601,
                    purchaseDate: pastPurchase, signedDate: newerTxSigned, expirationDate: pastExpiry, ownershipType: .purchased
                )))
                c.finish()
            })
            let afterRebuildSig = try XCTUnwrap(cache.getKnownGraceDeadlines()[1601]?.verifiedSignedDate)
            XCTAssertLessThan(abs(afterRebuildSig.timeIntervalSince(renewalSigned2)), 0.01, "完整快照重建绝不得把交易自身 signedDate 混充为续订签名版本（R8-P0-7 / R9-P2-3）")
        }

        // R8-P1-1: 跨实例墓碑解除同步：A 观察退款 S1 -> B 经更新完整正快照 S2 解除墓碑 -> A 必须同步清除旧 S1 墓碑且不回流
        do {
            let (suite, defaults) = makeIsolatedSuite()
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, storeKitInitDelay: 3600)
            let mA = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            let mB = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            let tBuy = Date(timeIntervalSinceNow: -200)
            let tS1 = Date(timeIntervalSinceNow: -100)
            let tS2 = Date(timeIntervalSinceNow: -10)

            try await mA.deliverTransaction(.success(.init(
                productID: "stub.lifetime", productType: .nonConsumable, id: 888, originalID: 888,
                purchaseDate: tBuy, signedDate: tS1, revocationDate: tS1, ownershipType: .purchased
            ))) {}
            try await mB.refreshEntitlements(from: AsyncStream { c in
                c.yield(.success(.init(
                    productID: "stub.lifetime", productType: .nonConsumable, id: 888, originalID: 888,
                    purchaseDate: tBuy, signedDate: tS2, ownershipType: .purchased
                )))
                c.finish()
            })
            // A 同步并做无关交付，绝不得将旧 S1 墓碑写回账本，且应认可 S2
            try await mA.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 889, originalID: 889,
                purchaseDate: Date(), expirationDate: Date(timeIntervalSinceNow: 3600), ownershipType: .purchased
            ))) {}
            let cache = PurchaseCache(userDefaults: defaults, config: config)
            XCTAssertFalse(cache.getRevokedTransactionIDs().contains(888), "A 无关提交绝不得将已解除的旧墓碑 888 写回账本（R8-P1-1）")
            XCTAssertNotNil(cache.getRawRevokedReversals()[888])
            XCTAssertEqual(mA.proAccessState(), .lifetime)
        }

        // R8-P1-2: 活跃订阅 1301 收到 isUpgraded=true 且仅阻止 lastValidationKey 删除：
        // 首次与保持故障重投均必须抛错且不得 finish，故障解除后第三次成功并清空验证时间
        do {
            let (suite, _) = makeIsolatedSuite()
            let defaults = SelectiveDropDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, maxOfflineGracePeriod: 3600, storeKitInitDelay: 3600)
            let m = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            let tBuy = Date(timeIntervalSinceNow: -60)
            let tExp = Date(timeIntervalSinceNow: 3600)
            try await m.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 1301, originalID: 1301,
                purchaseDate: tBuy, expirationDate: tExp, ownershipType: .purchased
            ))) {}
            let upgradeTx = EntitlementTransaction(
                productID: "stub.month", productType: .autoRenewable, id: 1301, originalID: 1301,
                purchaseDate: tBuy, expirationDate: tExp, isUpgraded: true, ownershipType: .purchased
            )
            defaults.blockedKeys = [config.lastValidationKey]
            let fin1 = LockedBool()
            do { try await m.deliverTransaction(.success(upgradeTx)) { fin1.set(true) }; XCTFail("Expected fail 1") } catch {}
            XCTAssertFalse(fin1.get())
            // 保持 lastValidationKey 删除失败重投：必须保留 validationTimeClear 义务继续抛错，不得提前 finish
            let fin2 = LockedBool()
            do { try await m.deliverTransaction(.success(upgradeTx)) { fin2.set(true) }; XCTFail("Expected fail 2") } catch {}
            XCTAssertFalse(fin2.get(), "isUpgraded 删除验证时间持续失败时重投绝不得提前 finish（R8-P1-2）")
            // R8-P1-5: 最后一个活跃订阅经 isUpgraded 移除后组状态必须为 .expired
            XCTAssertEqual(m.subscriptionGroupStatus, .expired, "最后一个订阅经 isUpgraded 移除后组状态必须收敛为 .expired（R8-P1-5）")

            defaults.blockedKeys = []
            let fin3 = LockedBool()
            try await m.deliverTransaction(.success(upgradeTx)) { fin3.set(true) }
            XCTAssertTrue(fin3.get())
            XCTAssertNil(PurchaseCache(userDefaults: defaults, config: config).getLastValidationTime())
        }

        // R8-P1-3, R8-P1-4, R8-P1-7: 自定义缓存默认 hasLifetimeEntitlement()==false 保留有效买断、
        // 附属账本写失败阻止 finish、且附属耐久层构造不迁移/删除宿主无命名空间旧键
        do {
            final class DefaultLifetimeCustomCache: PurchaseCacheProtocol {
                var purchases: Set<String> = []
                var valTime: Date? = nil
                var status: UserSubscriptionStatus? = nil
                var loginRej: Date? = nil
                var fgTime: Date? = nil
                func getLastValidPurchases() -> Set<String> { purchases }
                func setLastValidPurchases(_ p: Set<String>) { purchases = p }
                func getLastValidationTime() -> Date? { valTime }
                func setLastValidationTime(_ d: Date?) { valTime = d }
                func getCachedUserStatus() -> UserSubscriptionStatus? { status }
                func setCachedUserStatus(_ s: UserSubscriptionStatus) { status = s }
                func getLastLoginRejectionTime() -> Date? { loginRej }
                func setLastLoginRejectionTime(_ d: Date?) { loginRej = d }
                func getLastForegroundCheckTime() -> Date? { fgTime }
                func setLastForegroundCheckTime(_ d: Date?) { fgTime = d }
                func clearAllCache() { purchases = []; valTime = nil; status = nil }
                func getOfflineProtectionStatus(maxGracePeriod: TimeInterval) -> (isProtected: Bool, remainingTime: TimeInterval?) {
                    guard let valTime else { return (false, nil) }
                    let rem = maxGracePeriod - Date().timeIntervalSince(valTime)
                    return rem > 0 ? (true, rem) : (false, nil)
                }
                func shouldValidateOnStartup() -> Bool { false }
                func shouldCheckOnForeground() -> Bool { false }
                func isInLoginCooldown() -> Bool { false }
                func inferUserStatusFromPurchases() -> UserSubscriptionStatus { purchases.isEmpty ? .newUser : .activeSubscriber }
                // 故意不实现 hasLifetimeEntitlement/setLifetimeEntitlement，采用协议默认 false（R8-P1-3）
            }

            let (sidecarSuite, _) = makeIsolatedSuite()
            let sidecarDefaults = SelectiveDropDefaults(suiteName: sidecarSuite)!
            defer { sidecarDefaults.removePersistentDomain(forName: sidecarSuite) }
            // 播种无命名空间宿主旧键（R8-P1-7）
            sidecarDefaults.set(["legacy.prod"], forKey: "lastValidPurchases")

            let customCache = DefaultLifetimeCustomCache()
            let config = StoreKitConfiguration(namespace: sidecarSuite, storeKitInitDelay: 3600)
            let mA = StoreKitManager(
                catalog: .stub, config: config, purchaseCache: customCache, sidecarUserDefaults: sidecarDefaults
            )
            // 校验 R8-P1-7：附属耐久层初始化不得迁移或删除宿主旧键
            XCTAssertEqual(sidecarDefaults.stringArray(forKey: "lastValidPurchases"), ["legacy.prod"], "附属耐久层构造严禁迁移或删除宿主无命名空间旧键（R8-P1-7）")

            // 校验 R8-P1-4：附属账本写失败时自定义缓存交付必须抛错且不得 finish
            let sidecarConfig = StoreKitConfiguration(namespace: sidecarSuite + ".customDurability")
            sidecarDefaults.blockedKeys = [sidecarConfig.entitlementLedgerKey]
            let finBlocked = LockedBool()
            do {
                try await mA.deliverTransaction(.success(.init(
                    productID: "stub.lifetime", productType: .nonConsumable, id: 777, originalID: 777, purchaseDate: Date(), ownershipType: .purchased
                ))) { finBlocked.set(true) }
                XCTFail("Expected sidecar ledger write failure")
            } catch {}
            XCTAssertFalse(finBlocked.get(), "自定义缓存附属账本写入失败时绝不得 finish（R8-P1-4）")
            sidecarDefaults.blockedKeys = []

            // 正常交付买断并重建 B：即使 customCache.hasLifetimeEntitlement() 始终为默认 false，B 仍必须恢复 .lifetime（R8-P1-3）
            let finOK = LockedBool()
            try await mA.deliverTransaction(.success(.init(
                productID: "stub.lifetime", productType: .nonConsumable, id: 777, originalID: 777, purchaseDate: Date(), ownershipType: .purchased
            ))) { finOK.set(true) }
            XCTAssertTrue(finOK.get())
            let sidecarCache = PurchaseCache(userDefaults: sidecarDefaults, config: sidecarConfig, skipLegacyMigration: true)
            let sidecarLedger = try XCTUnwrap(sidecarCache.getEntitlementLedger())
            XCTAssertEqual(sidecarLedger.hasExplicitLifetimeDecision, true)
            XCTAssertEqual(sidecarLedger.hasLifetime, true)
            XCTAssertEqual(sidecarLedger.purchases, ["stub.lifetime"])
            XCTAssertEqual(sidecarLedger.snapshotEpoch, 0)
            XCTAssertEqual(sidecarLedger.namespaceVersion, 1)
            XCTAssertEqual(sidecarLedger.sources["stub.lifetime|1|777"]?.id, 777)
            XCTAssertNil(sidecarLedger.lastSubscriptionValidationTime)
            XCTAssertTrue(sidecarLedger.chainNegativeWatermarks.isEmpty)
            XCTAssertEqual(sidecarCache.getRawNamespaceVersion(), 1)

            let mB = StoreKitManager(
                catalog: .stub, config: config, purchaseCache: customCache, sidecarUserDefaults: sidecarDefaults
            )
            XCTAssertEqual(mB.proAccessState(), .lifetime, "采用默认 hasLifetimeEntitlement==false 的自定义缓存重建后绝不得丢失有效买断（R8-P1-3）")
        }

        // R8-P1-6: 并发显式 updateSubscriptionGroupStatus：查询 A 挂起、查询 B 成功发布更新续订状态与 Win-Back 资格，
        // 随后 A 迟到失败绝不得清空 B 已发布的结果
        do {
            let (suite, defaults) = makeIsolatedSuite()
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, storeKitInitDelay: 3600)
            let m = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            let tBuy = Date(timeIntervalSinceNow: -100)
            let tExp = Date(timeIntervalSinceNow: 3600)
            try await m.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 1901, originalID: 1901,
                purchaseDate: tBuy, signedDate: tBuy, expirationDate: tExp, ownershipType: .purchased
            ))) {}

            let queryAGate = DeterministicAsyncGate()
            let seqCounter = LockedInt()
            m.testGroupStatusGroupsOverride = ["g"]
            m.testGroupStatusFetcherOverride = { _ in
                let idx = seqCounter.get()
                seqCounter.inc()
                if idx == 0 {
                    // 查询 A 挂起后失败
                    await queryAGate.enterAndWait()
                    throw StoreError.networkError
                } else {
                    // 查询 B 立即成功发布 willAutoRenew = false 与 Win-Back 资格
                    return StoreKitManager.GroupStatusFetchResult(
                        snapshots: [
                            .init(
                                productID: "stub.month", id: 1901, originalID: 1901, ownershipType: .purchased,
                                purchaseDate: tBuy, expirationDate: tExp, signedDate: Date(),
                                revocationDate: nil, renewalState: .subscribed, renewalInfoVerified: true,
                                renewalInfoSignedDate: Date(), willAutoRenew: false, gracePeriodExpirationDate: nil
                            )
                        ],
                        winBackOfferIDs: ["wb_offer_1"]
                    )
                }
            }

            let queryA = Task { await m.updateSubscriptionGroupStatus() }
            await queryAGate.waitEntered()

            await m.updateSubscriptionGroupStatus()
            XCTAssertEqual(m.eligibleWinBackOfferIDs, ["wb_offer_1"])
            XCTAssertEqual(m.userStatus, .cancelledSubscriber)

            // 释放过时查询 A 使其失败
            await queryAGate.release()
            await queryA.value
            XCTAssertEqual(m.eligibleWinBackOfferIDs, ["wb_offer_1"], "过时组查询 A 失败绝不得清空较新查询 B 发布的 Win-Back 资格（R8-P1-6）")
            XCTAssertEqual(m.userStatus, .cancelledSubscriber, "过时组查询 A 失败绝不得清空较新查询 B 发布的续订意图（R8-P1-6）")
        }

        // R8-P1-8: 促销签名挂起期间切换签名器（A -> B），旧签名器 A 返回的结果必须被代次检查拒绝
        do {
            final class DummySigner: PromotionalOfferSigning {
                let id: String
                init(_ id: String) { self.id = id }
                func signingInfo(for product: Product, offer: Product.SubscriptionOffer) async throws -> PromotionalOfferSignature {
                    throw StoreError.offerNotAvailable
                }
            }
            let (suite, defaults) = makeIsolatedSuite()
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, storeKitInitDelay: 3600)
            let signerA = DummySigner("A")
            let signerB = DummySigner("B")
            let m = StoreKitManager(
                catalog: .stub, config: config,
                purchaseCache: PurchaseCache(userDefaults: defaults, config: config),
                promotionalOfferSigner: signerA
            )
            let signGate = DeterministicAsyncGate()
            let signingTask = Task {
                try await m.runSerializedWithCurrentSigner { _ in
                    await signGate.enterAndWait()
                    return "stale-signature-from-A"
                }
            }
            await signGate.waitEntered()
            m.setPromotionalOfferSigner(signerB)
            await signGate.release()
            do {
                _ = try await signingTask.value
                XCTFail("Expected StoreError.offerNotAvailable when signer swapped mid-flight")
            } catch StoreError.offerNotAvailable {
                // expected (R8-P1-8)
            }
        }

        // R8-P2-3 & R9-P2-3: 1e-5 秒版本排序容差精确边界测试（9e-6s < 1e-5s 视为同 purchaseDate；1.1e-5s > 1e-5s 视为严格先后）
        do {
            let (suite, defaults) = makeIsolatedSuite()
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, maxOfflineGracePeriod: 3600, storeKitInitDelay: 3600)
            let mA = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            let mB = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            let basePurchase = Date(timeIntervalSinceNow: -100)
            let nineMicroEarlier = Date(timeIntervalSince1970: basePurchase.timeIntervalSince1970 - 9e-6)
            let elevenMicroEarlier = Date(timeIntervalSince1970: nineMicroEarlier.timeIntervalSince1970 - 1.1e-5)
            let exp1 = Date(timeIntervalSinceNow: 600)
            let exp2 = Date(timeIntervalSinceNow: 86400)
            let exp3 = Date(timeIntervalSinceNow: 172800)

            try await mA.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 2100, originalID: 2100,
                purchaseDate: basePurchase, signedDate: basePurchase, expirationDate: exp1, ownershipType: .purchased
            ))) {}
            // 差值 9e-6s (< 1e-5s) 应视为同一 purchaseDate，按更晚的 exp2 胜出
            try await mB.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 2100, originalID: 2100,
                purchaseDate: nineMicroEarlier, signedDate: Date(), expirationDate: exp2, ownershipType: .purchased
            ))) {}
            let cache = PurchaseCache(userDefaults: defaults, config: config)
            let afterNineMicro = try XCTUnwrap(cache.getRawActiveSourceVersions()["stub.month|1|2100"]?.expirationDate)
            XCTAssertLessThan(abs(afterNineMicro.timeIntervalSince(exp2)), 0.001, "9µs (< 1e-5s) 差值应按同一 purchaseDate 比较 expirationDate（R9-P2-3）")

            // 差值 1.1e-5s (> 1e-5s) 应严格判定为更旧 purchaseDate，即使 exp3 更晚也不得覆盖 exp2
            try await mB.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 2100, originalID: 2100,
                purchaseDate: elevenMicroEarlier, signedDate: Date(), expirationDate: exp3, ownershipType: .purchased
            ))) {}
            let afterElevenMicro = try XCTUnwrap(cache.getRawActiveSourceVersions()["stub.month|1|2100"]?.expirationDate)
            XCTAssertLessThan(abs(afterElevenMicro.timeIntervalSince(exp2)), 0.001, "11µs (> 1e-5s) 严格更早的 purchaseDate 必须被判定为过时不得覆盖 exp2（R9-P2-3）")
        }
    }

    @MainActor
    func testRound9SurgicalRegressionGuards() async throws {
        // R9-P0-1: 同一组状态查询中，第 1 组即时消费 401 退款推进 revision 后，第 2 组返回的 402 已验证 .expired 绝不得被跳过
        do {
            let (suite, defaults) = makeIsolatedSuite()
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, maxOfflineGracePeriod: 3600, storeKitInitDelay: 3600)
            let m = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            let tBuy = Date(timeIntervalSinceNow: -86400 * 30)
            let pastExp = Date(timeIntervalSinceNow: -60)
            let futureExp = Date(timeIntervalSinceNow: 3600)

            // 401（正常月订阅）与 402（currentEntitlements 证明的宽限年订阅）同时有效
            try await m.refreshEntitlements(from: AsyncStream { c in
                c.yield(.success(.init(
                    productID: "stub.month", productType: .autoRenewable, id: 401, originalID: 401,
                    purchaseDate: tBuy, signedDate: tBuy, expirationDate: futureExp, ownershipType: .purchased
                )))
                c.yield(.success(.init(
                    productID: "stub.year", productType: .autoRenewable, id: 402, originalID: 402,
                    purchaseDate: tBuy, signedDate: tBuy, expirationDate: pastExp, ownershipType: .purchased
                )))
                c.finish()
            })
            XCTAssertTrue(m.purchasedProductIDs.contains("stub.month"))
            XCTAssertTrue(m.purchasedProductIDs.contains("stub.year"))

            m.testGroupStatusGroupsOverride = ["g1", "g2"]
            m.testGroupStatusFetcherOverride = { groupID in
                if groupID == "g1" {
                    return StoreKitManager.GroupStatusFetchResult(
                        snapshots: [
                            .init(
                                productID: "stub.month", id: 401, originalID: 401, ownershipType: .purchased,
                                purchaseDate: tBuy, expirationDate: futureExp, signedDate: Date(),
                                revocationDate: Date(), renewalState: .revoked,
                                renewalInfoVerified: false, willAutoRenew: nil, gracePeriodExpirationDate: nil
                            )
                        ],
                        winBackOfferIDs: []
                    )
                } else {
                    return StoreKitManager.GroupStatusFetchResult(
                        snapshots: [
                            .init(
                                productID: "stub.year", id: 402, originalID: 402, ownershipType: .purchased,
                                purchaseDate: tBuy, expirationDate: pastExp, signedDate: Date(),
                                revocationDate: nil, renewalState: .expired, renewalInfoVerified: true,
                                renewalInfoSignedDate: Date(), willAutoRenew: false, gracePeriodExpirationDate: nil
                            )
                        ],
                        winBackOfferIDs: []
                    )
                }
            }
            await m.updateSubscriptionGroupStatus()
            XCTAssertFalse(m.purchasedProductIDs.contains("stub.month"))
            XCTAssertFalse(m.purchasedProductIDs.contains("stub.year"), "第 1 组消费退款后，第 2 组返回的已验证 .expired 402 绝不得被跳过（R9-P0-1）")
            XCTAssertFalse(m.canAccessProFeatures())
            let cache = PurchaseCache(userDefaults: defaults, config: config)
            XCTAssertTrue(cache.getRawActiveSourceVersions().isEmpty)
            XCTAssertTrue(cache.getEntitlementLedger()?.sources.isEmpty ?? false)
        }

        // R9-P0-2: 并发组查询 A（先启动，返回空）先于查询 B（后启动，返回已验证 .expired）完成，B 的过期状态仍必须生效
        do {
            let (suite, defaults) = makeIsolatedSuite()
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, maxOfflineGracePeriod: 3600, storeKitInitDelay: 3600)
            let m = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            let tBuy = Date(timeIntervalSinceNow: -86400 * 30)
            let pastExp = Date(timeIntervalSinceNow: -60)

            try await m.refreshEntitlements(from: AsyncStream { c in
                c.yield(.success(.init(
                    productID: "stub.month", productType: .autoRenewable, id: 501, originalID: 501,
                    purchaseDate: tBuy, signedDate: tBuy, expirationDate: pastExp, ownershipType: .purchased
                )))
                c.finish()
            })
            XCTAssertTrue(m.canAccessProFeatures())

            let gateA = DeterministicAsyncGate()
            let gateB = DeterministicAsyncGate()
            let seq = LockedInt()
            m.testGroupStatusGroupsOverride = ["g"]
            m.testGroupStatusFetcherOverride = { _ in
                let idx = seq.get()
                seq.inc()
                if idx == 0 {
                    await gateA.enterAndWait()
                    return StoreKitManager.GroupStatusFetchResult(snapshots: [], winBackOfferIDs: [])
                } else {
                    await gateB.enterAndWait()
                    return StoreKitManager.GroupStatusFetchResult(
                        snapshots: [
                            .init(
                                productID: "stub.month", id: 501, originalID: 501, ownershipType: .purchased,
                                purchaseDate: tBuy, expirationDate: pastExp, signedDate: Date(),
                                revocationDate: nil, renewalState: .expired, renewalInfoVerified: true,
                                renewalInfoSignedDate: Date(), willAutoRenew: false, gracePeriodExpirationDate: nil
                            )
                        ],
                        winBackOfferIDs: []
                    )
                }
            }
            let queryA = Task { await m.updateSubscriptionGroupStatus() }
            await gateA.waitEntered()
            let queryB = Task { await m.updateSubscriptionGroupStatus() }
            await gateB.waitEntered()

            // A 先返回空结果完成，再释放 B 返回 .expired
            await gateA.release()
            await queryA.value
            await gateB.release()
            await queryB.value
            XCTAssertFalse(m.canAccessProFeatures(), "较早完成的空查询 A 绝不得阻断较晚查询 B 的已验证 .expired 证据（R9-P0-2）")
        }

        // R9-P0-3: (A) 历史独立链退款同样持久化链负水位线，阻止 300 撤销后重放链 50 旧正交易 100；
        // (B) 升级交易 1301 跨重启后同 ID 同版本正交易重放必须保持拒绝
        do {
            // (A)
            let (sA, dA) = makeIsolatedSuite()
            defer { dA.removePersistentDomain(forName: sA) }
            let cfgA = StoreKitConfiguration(namespace: sA, maxOfflineGracePeriod: 3600, storeKitInitDelay: 3600)
            let mA = StoreKitManager(catalog: .stub, config: cfgA, purchaseCache: PurchaseCache(userDefaults: dA, config: cfgA))
            let t100 = Date(timeIntervalSinceNow: -3000)
            let t200 = Date(timeIntervalSinceNow: -2000)
            let t300 = Date(timeIntervalSinceNow: -100)
            let tExp = Date(timeIntervalSinceNow: 86400)

            try await mA.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 300, originalID: 60,
                purchaseDate: t300, signedDate: t300, expirationDate: tExp, ownershipType: .purchased
            ))) {}
            // 收到链 50 历史退款 200（100 < 200 < 300，命中 hasSupersededOnlyOtherChain）
            try await mA.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 200, originalID: 50,
                purchaseDate: t200, signedDate: t200, expirationDate: tExp, revocationDate: t200, ownershipType: .purchased
            ))) {}
            let cacheA = PurchaseCache(userDefaults: dA, config: cfgA)
            XCTAssertEqual(cacheA.getRawChainNegativeWatermarks()["stub.month|1|50"]?.id, 200, "历史独立链退款必须保存所属链负水位线（R9-P0-3A）")
            // 撤销 300 后重放链 50 旧正交易 100
            try await mA.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 300, originalID: 60,
                purchaseDate: t300, signedDate: Date(), expirationDate: tExp, revocationDate: Date(), ownershipType: .purchased
            ))) {}
            try await mA.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 100, originalID: 50,
                purchaseDate: t100, signedDate: t100, expirationDate: tExp, ownershipType: .purchased
            ))) {}
            XCTAssertFalse(mA.canAccessProFeatures(), "历史链 50 退款 200 后重放旧正交易 100 必须被链水位线拒绝（R9-P0-3A）")

            // (B) 升级交易跨重启重放
            let (sB, dB) = makeIsolatedSuite()
            defer { dB.removePersistentDomain(forName: sB) }
            let cfgB = StoreKitConfiguration(namespace: sB, maxOfflineGracePeriod: 3600, storeKitInitDelay: 3600)
            let mB = StoreKitManager(catalog: .stub, config: cfgB, purchaseCache: PurchaseCache(userDefaults: dB, config: cfgB))
            let tx1301Pos = EntitlementTransaction(
                productID: "stub.month", productType: .autoRenewable, id: 1301, originalID: 1301,
                purchaseDate: t300, signedDate: t300, expirationDate: tExp, ownershipType: .purchased
            )
            let tx1301Upg = EntitlementTransaction(
                productID: "stub.month", productType: .autoRenewable, id: 1301, originalID: 1301,
                purchaseDate: t300, signedDate: t300, expirationDate: tExp, isUpgraded: true, ownershipType: .purchased
            )
            try await mB.deliverTransaction(.success(tx1301Pos)) {}
            try await mB.deliverTransaction(.success(tx1301Upg)) {}
            let cacheB = PurchaseCache(userDefaults: dB, config: cfgB)
            XCTAssertEqual(cacheB.getRawChainNegativeWatermarks()["stub.month|1|1301"]?.kind, .upgraded)
            let rebuiltB = StoreKitManager(catalog: .stub, config: cfgB, purchaseCache: PurchaseCache(userDefaults: dB, config: cfgB))
            try await rebuiltB.deliverTransaction(.success(tx1301Pos)) {}
            XCTAssertFalse(rebuiltB.canAccessProFeatures(), "已升级交易 1301 跨重启后同版本正交易重放必须保持拒绝（R9-P0-3B）")
        }

        // R9-P0-4 & R11-P2-3: 连续分键写失败（覆盖账本阻塞与反方向 activeTransactionVersionsKey 阻塞），
        // 断言失败期间原始来源、账本、epoch 与 namespaceVersion，恢复后 A 退款 42 绝不得复活 1
        for blockLedger in [true, false] {
            let (suite, _) = makeIsolatedSuite()
            let defaults = SelectiveDropDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, storeKitInitDelay: 3600)
            let mA = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            let mB = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            let cache = PurchaseCache(userDefaults: defaults, config: config)
            let tOld = Date(timeIntervalSinceNow: -2000)
            let tNew = Date(timeIntervalSinceNow: -100)
            let tx42 = EntitlementTransaction(productID: "stub.lifetime", productType: .nonConsumable, id: 42, originalID: 42, purchaseDate: tNew, ownershipType: .purchased)
            let tx1 = EntitlementTransaction(productID: "stub.lifetime", productType: .nonConsumable, id: 1, originalID: 1, purchaseDate: tOld, ownershipType: .familyShared)

            try await mA.deliverTransaction(.success(tx42)) {}
            try await mA.deliverTransaction(.success(tx1)) {}
            let epochBeforeFault = cache.getRawSnapshotEpoch()
            let nsBeforeFault = cache.getRawNamespaceVersion()

            let tx42Updated = EntitlementTransaction(
                productID: "stub.lifetime", productType: .nonConsumable, id: 42, originalID: 42,
                purchaseDate: tNew, signedDate: Date(), ownershipType: .purchased
            )
            defaults.blockedKeys = [blockLedger ? config.entitlementLedgerKey : config.activeTransactionVersionsKey]
            do {
                try await mA.refreshEntitlements(from: AsyncStream { c in c.yield(.success(tx42Updated)); c.yield(.success(tx1)); c.finish() })
                XCTFail("Expected A fail")
            } catch {}
            do {
                try await mB.refreshEntitlements(from: AsyncStream { c in c.yield(.success(tx42Updated)); c.finish() })
                XCTFail("Expected B fail")
            } catch {}
            // 断言故障期间版本未推进且对称交集已排除来源 1（R11-P2-3）
            XCTAssertEqual(cache.getRawSnapshotEpoch(), epochBeforeFault)
            XCTAssertEqual(cache.getRawNamespaceVersion(), nsBeforeFault)
            XCTAssertNil(cache.getActiveSourceVersions()["stub.lifetime|2|1"])
            let midLedger = try XCTUnwrap(cache.getEntitlementLedger())
            if blockLedger {
                XCTAssertNil(cache.getRawActiveSourceVersions()["stub.lifetime|2|1"])
                XCTAssertNotNil(midLedger.sources["stub.lifetime|2|1"])
            } else {
                XCTAssertNotNil(cache.getRawActiveSourceVersions()["stub.lifetime|2|1"])
                XCTAssertNil(midLedger.sources["stub.lifetime|2|1"])
            }
            defaults.blockedKeys = []

            try await mA.deliverTransaction(.success(.init(
                productID: "stub.lifetime", productType: .nonConsumable, id: 42, originalID: 42, purchaseDate: tNew, revocationDate: Date(), ownershipType: .purchased
            ))) {}
            XCTAssertEqual(mA.proAccessState(), .none, "连续分键写失败不得使已确认来源 1 退化为未确认并在后续交付复活（R9-P0-4 / R11-P2-3）")
            XCTAssertTrue(cache.getRawActiveSourceVersions().isEmpty)
            let finalLedger = try XCTUnwrap(cache.getEntitlementLedger())
            XCTAssertTrue(finalLedger.sources.isEmpty)
        }

        // R9-P0-5: 仅阻止 snapshotEpochKey 写入时，B clearOfflineCache() 后存活实例 A 仍必须收敛为 .none
        do {
            let (suite, _) = makeIsolatedSuite()
            let defaults = SelectiveDropDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, storeKitInitDelay: 3600)
            let mA = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            let mB = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            try await mA.deliverTransaction(.success(.init(
                productID: "stub.lifetime", productType: .nonConsumable, id: 42, originalID: 42, purchaseDate: Date(), ownershipType: .purchased
            ))) {}
            XCTAssertEqual(mA.proAccessState(), .lifetime)

            defaults.blockedKeys = [config.snapshotEpochKey]
            mB.clearOfflineCache()
            defaults.blockedKeys = []

            XCTAssertEqual(mA.proAccessState(), .none, "仅阻止 snapshotEpochKey 写入时，跨实例重置后 A 仍必须清除旧买断（R9-P0-5）")
        }

        // R9-P0-6: 仅阻止 chainNegativeWatermarksKey 写入时，退款 200 保持故障重投绝不得提前 finish
        do {
            let (suite, _) = makeIsolatedSuite()
            let defaults = SelectiveDropDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, maxOfflineGracePeriod: 3600, storeKitInitDelay: 3600)
            let m = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            let t1 = Date(timeIntervalSinceNow: -2000)
            let t2 = Date(timeIntervalSinceNow: -100)
            let tExp = Date(timeIntervalSinceNow: 86400)

            try await m.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 100, originalID: 50,
                purchaseDate: t1, signedDate: t1, expirationDate: tExp, ownershipType: .purchased
            ))) {}
            let refund200 = EntitlementTransaction(
                productID: "stub.month", productType: .autoRenewable, id: 200, originalID: 50,
                purchaseDate: t2, signedDate: t2, expirationDate: tExp, revocationDate: Date(), ownershipType: .purchased
            )
            defaults.blockedKeys = [config.chainNegativeWatermarksKey]
            let fin1 = LockedBool()
            do { try await m.deliverTransaction(.success(refund200)) { fin1.set(true) }; XCTFail("Expected fail 1") } catch {}
            XCTAssertFalse(fin1.get())
            let fin2 = LockedBool()
            do { try await m.deliverTransaction(.success(refund200)) { fin2.set(true) }; XCTFail("Expected fail 2") } catch {}
            XCTAssertFalse(fin2.get(), "chainNegativeWatermarksKey 持续写入失败时重投退款 200 绝不得提前 finish（R9-P0-6）")
            defaults.blockedKeys = []
            let fin3 = LockedBool()
            try await m.deliverTransaction(.success(refund200)) { fin3.set(true) }
            XCTAssertTrue(fin3.get())
            XCTAssertEqual(PurchaseCache(userDefaults: defaults, config: config).getRawChainNegativeWatermarks()["stub.month|1|50"]?.id, 200)
        }

        // R9-P0-7: (A) 全新缓存首次交付阻塞 entitlementLedgerKey，重启不得恢复 .offlineProtected；
        // (B) 既有账本 T0 过期后新交付阻塞 namespaceVersionKey，账本与原始时间均不得推进为 T1
        do {
            // (A)
            let (sA, _) = makeIsolatedSuite()
            let dA = SelectiveDropDefaults(suiteName: sA)!
            defer { dA.removePersistentDomain(forName: sA) }
            let cfgA = StoreKitConfiguration(namespace: sA, maxOfflineGracePeriod: 3600, storeKitInitDelay: 3600)
            let mA = StoreKitManager(catalog: .stub, config: cfgA, purchaseCache: PurchaseCache(userDefaults: dA, config: cfgA))
            dA.blockedKeys = [cfgA.entitlementLedgerKey]
            do {
                try await mA.deliverTransaction(.success(.init(
                    productID: "stub.month", productType: .autoRenewable, id: 701, originalID: 701,
                    purchaseDate: Date(), expirationDate: Date(timeIntervalSinceNow: 3600), ownershipType: .purchased
                ))) {}
                XCTFail("Expected fail")
            } catch {}
            dA.blockedKeys = []
            XCTAssertNil(PurchaseCache(userDefaults: dA, config: cfgA).getLastValidationTime(), "首次账本写失败绝不得写入未确认验证时间 T1（R9-P0-7A）")
            let rebuiltA = StoreKitManager(catalog: .stub, config: cfgA, purchaseCache: PurchaseCache(userDefaults: dA, config: cfgA))
            XCTAssertEqual(rebuiltA.proAccessState(), .none)

            // (B)
            let (sB, _) = makeIsolatedSuite()
            let dB = SelectiveDropDefaults(suiteName: sB)!
            defer { dB.removePersistentDomain(forName: sB) }
            let cfgB = StoreKitConfiguration(namespace: sB, maxOfflineGracePeriod: 60, storeKitInitDelay: 3600)
            let cacheB = PurchaseCache(userDefaults: dB, config: cfgB)
            let mB1 = StoreKitManager(catalog: .stub, config: cfgB, purchaseCache: cacheB)
            try await mB1.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 702, originalID: 702,
                purchaseDate: Date(timeIntervalSinceNow: -200), expirationDate: Date(timeIntervalSinceNow: 3600), ownershipType: .purchased
            ))) {}
            let mB2 = StoreKitManager(catalog: .stub, config: cfgB, purchaseCache: PurchaseCache(userDefaults: dB, config: cfgB))
            let expiredT0 = Date(timeIntervalSinceNow: -120)
            cacheB.setLastValidationTime(expiredT0)

            dB.blockedKeys = [cfgB.namespaceVersionKey]
            do {
                try await mB1.deliverTransaction(.success(.init(
                    productID: "stub.month", productType: .autoRenewable, id: 703, originalID: 702,
                    purchaseDate: Date(), expirationDate: Date(timeIntervalSinceNow: 7200), ownershipType: .purchased
                ))) {}
                XCTFail("Expected namespaceVersionKey failure")
            } catch {}
            dB.blockedKeys = []
            XCTAssertEqual(mB2.proAccessState(), .none, "原始 namespaceVersionKey 写入失败时绝不得向存活实例发布未确认的 T1（R9-P0-7B）")
            let rebuiltB = StoreKitManager(catalog: .stub, config: cfgB, purchaseCache: PurchaseCache(userDefaults: dB, config: cfgB))
            XCTAssertEqual(rebuiltB.proAccessState(), .none)
        }

        // R9-P0-8: 同交易 (id, purchaseDate, expirationDate) 重建后拥有更新 tx.signedDate (X2)，
        // 随后到达 tx.signedDate 较旧 (X1 < X2) 但 renewalInfoSignedDate 更新 (R2 > R1) 的 .inGracePeriod，仍必须合并为更早截止时间 D2
        do {
            let (suite, defaults) = makeIsolatedSuite()
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, maxOfflineGracePeriod: 3600, storeKitInitDelay: 3600)
            let m = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            let pastPurchase = Date(timeIntervalSinceNow: -86400 * 30)
            let pastExpiry = Date(timeIntervalSinceNow: -3600)
            let x1 = Date(timeIntervalSinceNow: -500)
            let x2 = Date(timeIntervalSinceNow: -50)
            let r1 = Date(timeIntervalSinceNow: -200)
            let r2 = Date(timeIntervalSinceNow: -10)
            let d1 = Date(timeIntervalSinceNow: 7200)
            let d2 = Date(timeIntervalSinceNow: 120)

            try await m.refreshEntitlements(from: AsyncStream { c in
                c.yield(.success(.init(
                    productID: "stub.month", productType: .autoRenewable, id: 1601, originalID: 1601,
                    purchaseDate: pastPurchase, signedDate: x1, expirationDate: pastExpiry, ownershipType: .purchased
                )))
                c.finish()
            })
            m.applyVerifiedSubscriptionStatusSnapshots([
                .init(
                    productID: "stub.month", id: 1601, originalID: 1601, ownershipType: .purchased,
                    purchaseDate: pastPurchase, expirationDate: pastExpiry, signedDate: x1,
                    revocationDate: nil, renewalState: .inGracePeriod, renewalInfoVerified: true,
                    renewalInfoSignedDate: r1, willAutoRenew: true, gracePeriodExpirationDate: d1
                )
            ])
            // 完整快照重建为较新的交易签名 X2
            try await m.refreshEntitlements(from: AsyncStream { c in
                c.yield(.success(.init(
                    productID: "stub.month", productType: .autoRenewable, id: 1601, originalID: 1601,
                    purchaseDate: pastPurchase, signedDate: x2, expirationDate: pastExpiry, ownershipType: .purchased
                )))
                c.finish()
            })
            // 到达 X1 < X2 但 R2 > R1 的宽限状态（缩短截止时间至 D2）
            m.applyVerifiedSubscriptionStatusSnapshots([
                .init(
                    productID: "stub.month", id: 1601, originalID: 1601, ownershipType: .purchased,
                    purchaseDate: pastPurchase, expirationDate: pastExpiry, signedDate: x1,
                    revocationDate: nil, renewalState: .inGracePeriod, renewalInfoVerified: true,
                    renewalInfoSignedDate: r2, willAutoRenew: true, gracePeriodExpirationDate: d2
                )
            ])
            let cache = PurchaseCache(userDefaults: defaults, config: config)
            let storedGraceEnd = try XCTUnwrap(cache.getRawActiveSourceVersions()["stub.month|1|1601"]?.gracePeriodExpirationDate)
            let storedTxSigned = try XCTUnwrap(cache.getRawActiveSourceVersions()["stub.month|1|1601"]?.signedDate)
            XCTAssertLessThan(abs(storedGraceEnd.timeIntervalSince(d2)), 0.01, "较旧 tx.signedDate 不得阻断更新 renewalInfoSignedDate 对宽限截止时间的修正（R9-P0-8）")
            XCTAssertLessThan(abs(storedTxSigned.timeIntervalSince(x2)), 0.01, "合并续订证据时必须保留交易本身较新的 signedDate X2（R9-P0-8）")
        }

        // R9-P1-1: 订阅墓碑解除后，原观察退款的实例 A 必须同步解除 .revoked 组状态并清除旧撤销水位线
        do {
            let (suite, defaults) = makeIsolatedSuite()
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, maxOfflineGracePeriod: 3600, storeKitInitDelay: 3600)
            let mA = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            let mB = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            let tBuy = Date(timeIntervalSinceNow: -200)
            let tS1 = Date(timeIntervalSinceNow: -100)
            let tS2 = Date(timeIntervalSinceNow: -10)
            let tExp = Date(timeIntervalSinceNow: 3600)

            try await mA.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 888, originalID: 888,
                purchaseDate: tBuy, signedDate: tS1, expirationDate: tExp, revocationDate: tS1, ownershipType: .purchased
            ))) {}
            XCTAssertEqual(mA.subscriptionGroupStatus, .revoked)

            try await mB.refreshEntitlements(from: AsyncStream { c in
                c.yield(.success(.init(
                    productID: "stub.month", productType: .autoRenewable, id: 888, originalID: 888,
                    purchaseDate: tBuy, signedDate: tS2, expirationDate: tExp, ownershipType: .purchased
                )))
                c.finish()
            })
            XCTAssertEqual(mA.proAccessState(), .offlineProtected, "订阅墓碑经更新完整正快照合法解除后，原实例 A 不得继续卡在 .revoked（R9-P1-1）")
            // A 执行无关买断交付后，旧 S1 撤销水位线不得回流账本
            try await mA.deliverTransaction(.success(.init(
                productID: "stub.lifetime", productType: .nonConsumable, id: 890, originalID: 890, purchaseDate: Date(), ownershipType: .purchased
            ))) {}
            let cache = PurchaseCache(userDefaults: defaults, config: config)
            let ledgerAfterReversal = try XCTUnwrap(cache.getEntitlementLedger(), "解除撤销并交付买断后账本必须存在（R10-P2-2）")
            XCTAssertNil(ledgerAfterReversal.chainNegativeWatermarks["stub.month|1|888"])
        }

        // R9-P1-2: isUpgraded 删除 lastValidationKey 失败后重建实例，保持故障重投仍必须抛错不得提前 finish
        do {
            let (suite, _) = makeIsolatedSuite()
            let defaults = SelectiveDropDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, maxOfflineGracePeriod: 3600, storeKitInitDelay: 3600)
            let m1 = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            let tBuy = Date(timeIntervalSinceNow: -60)
            let tExp = Date(timeIntervalSinceNow: 3600)
            try await m1.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 1301, originalID: 1301,
                purchaseDate: tBuy, expirationDate: tExp, ownershipType: .purchased
            ))) {}
            let upgradeTx = EntitlementTransaction(
                productID: "stub.month", productType: .autoRenewable, id: 1301, originalID: 1301,
                purchaseDate: tBuy, expirationDate: tExp, isUpgraded: true, ownershipType: .purchased
            )
            defaults.blockedKeys = [config.lastValidationKey]
            do { try await m1.deliverTransaction(.success(upgradeTx)) {}; XCTFail("Expected fail 1") } catch {}

            // 重建 manager（清空内存 pendingPersistenceByID），保持 lastValidationKey 阻塞重投
            let m2 = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            let finRebuilt = LockedBool()
            do { try await m2.deliverTransaction(.success(upgradeTx)) { finRebuilt.set(true) }; XCTFail("Expected fail after rebuild") } catch {}
            XCTAssertFalse(finRebuilt.get(), "重建实例后若磁盘仍残留未清除验证时间，重投 isUpgraded 绝不得提前 finish（R9-P1-2）")

            defaults.blockedKeys = []
            let finOK = LockedBool()
            try await m2.deliverTransaction(.success(upgradeTx)) { finOK.set(true) }
            XCTAssertTrue(finOK.get())
            XCTAssertNil(PurchaseCache(userDefaults: defaults, config: config).getLastValidationTime())
        }

        // R9-P1-3: 组状态提交因 namespaceVersionKey 写入失败后，恢复写入并重复相同组状态查询必须修复原始版本键
        do {
            let (suite, _) = makeIsolatedSuite()
            let defaults = SelectiveDropDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, maxOfflineGracePeriod: 3600, storeKitInitDelay: 3600)
            let m = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            let tBuy = Date(timeIntervalSinceNow: -100)
            let tExp = Date(timeIntervalSinceNow: 3600)
            try await m.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 931, originalID: 931,
                purchaseDate: tBuy, signedDate: tBuy, expirationDate: tExp, ownershipType: .purchased
            ))) {}
            let cache = PurchaseCache(userDefaults: defaults, config: config)
            let nsBefore = cache.getRawNamespaceVersion()

            let revSnap = StoreKitManager.VerifiedSubscriptionStatusSnapshot(
                productID: "stub.month", id: 931, originalID: 931, ownershipType: .purchased,
                purchaseDate: tBuy, expirationDate: tExp, signedDate: Date(),
                revocationDate: Date(), renewalState: .revoked,
                renewalInfoVerified: false, willAutoRenew: nil, gracePeriodExpirationDate: nil
            )
            defaults.blockedKeys = [config.namespaceVersionKey]
            m.applyVerifiedSubscriptionStatusSnapshots([revSnap])
            XCTAssertEqual(cache.getRawNamespaceVersion(), nsBefore)
            defaults.blockedKeys = []

            // 重复相同退款快照必须进入持久化修复原始 namespaceVersionKey
            m.applyVerifiedSubscriptionStatusSnapshots([revSnap])
            XCTAssertGreaterThan(cache.getRawNamespaceVersion(), nsBefore, "重复相同组状态查询必须修复此前写入失败的原始 namespaceVersionKey（R9-P1-3）")
        }

        // R9-P1-4 & R10-P2-1: 替代扫描跟随期间另一 manager 重置共享缓存，原等待者 A 必须终止而非发起第 3 条流
        do {
            let (suite, defaults) = makeIsolatedSuite()
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, foregroundCheckInterval: 0, foregroundRefundCheckInterval: 0, storeKitInitDelay: 3600)
            let service = ControlledEntitlementsService(maxExpectedStreams: 2)
            let mA = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config), storeKitService: service)
            let mB = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))

            let followGate = DeterministicAsyncGate()
            let finishedWorkers = LockedInt()
            mA.testBeforeSharedRefreshFollowHook = { await followGate.enterAndWait() }
            mA.testOnSharedRefreshWorkerFinished = { finishedWorkers.inc() }

            let fgA = Task { await mA.handleAppWillEnterForeground() }
            await service.waitUntilStreamCount(1)
            let restoreA2 = Task { try? await mA.restorePurchases() }
            await service.waitUntilStreamCount(2)
            await followGate.waitEntered()

            // 跨实例重置共享命名空间，随后结束流 0/流 1
            mB.clearOfflineCache()
            await service.finishStream(at: 1)
            await service.finishStream(at: 0)
            await awaitTaskWithTimeout(
                restoreA2,
                timeoutSeconds: 2.0,
                message: "跨实例重置后 restoreA2 必须在有界时间内结束（R10-P2-1）"
            ) {
                await followGate.release()
                await service.finishAllStreams()
            }
            await assertWaitUntil(timeoutSeconds: 1.0, "跨实例重置后替代流 worker 必须完成") {
                finishedWorkers.get() >= 2
            }
            mA.testBeforeSharedRefreshFollowHook = nil
            await followGate.release()
            await awaitTaskWithTimeout(
                fgA,
                timeoutSeconds: 2.0,
                message: "跨实例重置后原等待者 A 必须在有界时间内终止（R10-P2-1）"
            ) {
                await followGate.release()
                await service.finishAllStreams()
            }
            await service.finishAllStreams()
            let streams = await service.streamCallCount()
            XCTAssertEqual(streams, 2, "跨实例共享重置后，原等待者 A 必须终止而不得发起第 3 条流（R9-P1-4）")
        }

        // R9-P1-5: 订阅来源整体替换（月订阅 willAutoRenew=false -> 完整快照仅含年订阅 B 无续订信息）不得继承旧续订意图
        do {
            let (suite, defaults) = makeIsolatedSuite()
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, maxOfflineGracePeriod: 3600, storeKitInitDelay: 3600)
            let m = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            let tBuy = Date(timeIntervalSinceNow: -100)
            let tExp = Date(timeIntervalSinceNow: 3600)

            try await m.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 1001, originalID: 1001,
                purchaseDate: tBuy, signedDate: tBuy, expirationDate: tExp, ownershipType: .purchased
            ))) {}
            m.applyVerifiedSubscriptionStatusSnapshots([
                .init(
                    productID: "stub.month", id: 1001, originalID: 1001, ownershipType: .purchased,
                    purchaseDate: tBuy, expirationDate: tExp, signedDate: Date(),
                    revocationDate: nil, renewalState: .subscribed, renewalInfoVerified: true,
                    renewalInfoSignedDate: Date(), willAutoRenew: false, gracePeriodExpirationDate: nil
                )
            ])
            XCTAssertEqual(m.userStatus, .cancelledSubscriber)

            // 完整快照替换为不同来源年订阅 B（尚无续订元数据）
            try await m.refreshEntitlements(from: AsyncStream { c in
                c.yield(.success(.init(
                    productID: "stub.year", productType: .autoRenewable, id: 2002, originalID: 2002,
                    purchaseDate: Date(), signedDate: Date(), expirationDate: Date(timeIntervalSinceNow: 86400 * 30), ownershipType: .purchased
                )))
                c.finish()
            })
            XCTAssertEqual(m.userStatus, .activeSubscriber, "主要有效订阅替换为不同来源且无匹配续订信息时，绝不得继承旧订阅的 willAutoRenew=false（R9-P1-5）")
        }
    }

    @MainActor
    func testRound10ClosureRegressionGuards() async throws {
        // R10-P0-1 (A & B): 同交易已验证续订证据在 .inGracePeriod / .expired / .inBillingRetryPeriod 间对称比较
        do {
            let (suite, defaults) = makeIsolatedSuite()
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, maxOfflineGracePeriod: 3600, storeKitInitDelay: 3600)
            let m = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            let tBuy = Date(timeIntervalSinceNow: -600)
            let tExp = Date(timeIntervalSinceNow: -60)
            let tX1 = Date(timeIntervalSinceNow: -50)
            let tX2 = Date(timeIntervalSinceNow: -10)
            let tR1 = Date(timeIntervalSinceNow: -40)
            let tR2 = Date(timeIntervalSinceNow: -20)
            let tR3 = Date(timeIntervalSinceNow: -5)
            let tD1 = Date(timeIntervalSinceNow: 1800)

            // 建立宽限记录，续订签名 R2，截止未来 D1
            try await m.refreshEntitlements(from: AsyncStream { c in
                c.yield(.success(.init(
                    productID: "stub.month", productType: .autoRenewable, id: 1611, originalID: 1611,
                    purchaseDate: tBuy, signedDate: tX1, expirationDate: tExp, ownershipType: .purchased
                )))
                c.finish()
            })
            m.applyVerifiedSubscriptionStatusSnapshots([
                .init(
                    productID: "stub.month", id: 1611, originalID: 1611, ownershipType: .purchased,
                    purchaseDate: tBuy, expirationDate: tExp, signedDate: tX1,
                    revocationDate: nil, renewalState: .inGracePeriod, renewalInfoVerified: true,
                    renewalInfoSignedDate: tR2, willAutoRenew: true, gracePeriodExpirationDate: tD1
                )
            ])
            XCTAssertTrue(m.proAccessState().grantsAccess)

            // 场景 B: 较早启动的并发查询迟到返回 .expired（同 tx.signedDate，更旧续订签名 R1 < R2）绝不得删除更新宽限
            m.applyVerifiedSubscriptionStatusSnapshots([
                .init(
                    productID: "stub.month", id: 1611, originalID: 1611, ownershipType: .purchased,
                    purchaseDate: tBuy, expirationDate: tExp, signedDate: tX1,
                    revocationDate: nil, renewalState: .expired, renewalInfoVerified: true,
                    renewalInfoSignedDate: tR1, willAutoRenew: false, gracePeriodExpirationDate: nil
                )
            ])
            XCTAssertTrue(m.proAccessState().grantsAccess, "更旧续订签名 R1 < R2 的 .expired 绝不得删除更新宽限 R2（R10-P0-1B）")

            // 完整快照将交易签名从 X1 更新至 X2
            try await m.refreshEntitlements(from: AsyncStream { c in
                c.yield(.success(.init(
                    productID: "stub.month", productType: .autoRenewable, id: 1611, originalID: 1611,
                    purchaseDate: tBuy, signedDate: tX2, expirationDate: tExp, ownershipType: .purchased
                )))
                c.finish()
            })
            XCTAssertTrue(m.proAccessState().grantsAccess)

            // 场景 A: 收到同交易已验证 .expired，X1 < X2 但 R3 > R2，必须撤销授权
            m.applyVerifiedSubscriptionStatusSnapshots([
                .init(
                    productID: "stub.month", id: 1611, originalID: 1611, ownershipType: .purchased,
                    purchaseDate: tBuy, expirationDate: tExp, signedDate: tX1,
                    revocationDate: nil, renewalState: .expired, renewalInfoVerified: true,
                    renewalInfoSignedDate: tR3, willAutoRenew: false, gracePeriodExpirationDate: nil
                )
            ])
            XCTAssertEqual(m.proAccessState(), .none, "更新续订签名 R3 > R2 的已验证 .expired 即使伴随较旧 tx.signedDate 也必须撤销宽限（R10-P0-1A）")
            let rebuilt = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            XCTAssertEqual(rebuilt.proAccessState(), .none)
        }

        // R10-P0-2 (A & B): 同链历史升级持久化水位线 & 退款水位线写入失败后插入同链新交易仍不得提前 finish
        do {
            // (A) 同链历史升级跨空快照与重建不得复活
            let (sA, dA) = makeIsolatedSuite()
            defer { dA.removePersistentDomain(forName: sA) }
            let cfgA = StoreKitConfiguration(namespace: sA, maxOfflineGracePeriod: 3600, storeKitInitDelay: 3600)
            let mA = StoreKitManager(catalog: .stub, config: cfgA, purchaseCache: PurchaseCache(userDefaults: dA, config: cfgA))
            let t1 = Date(timeIntervalSinceNow: -200)
            let t2 = Date(timeIntervalSinceNow: -100)
            let tExp1 = Date(timeIntervalSinceNow: 3600)
            let tExp2 = Date(timeIntervalSinceNow: 7200)
            let tx1301 = EntitlementTransaction(
                productID: "stub.month", productType: .autoRenewable, id: 1301, originalID: 1301,
                purchaseDate: t1, signedDate: t1, expirationDate: tExp1, ownershipType: .purchased
            )
            let tx1302 = EntitlementTransaction(
                productID: "stub.month", productType: .autoRenewable, id: 1302, originalID: 1301,
                purchaseDate: t2, signedDate: t2, expirationDate: tExp2, ownershipType: .purchased
            )
            try await mA.deliverTransaction(.success(tx1301)) {}
            try await mA.deliverTransaction(.success(tx1302)) {}
            // 1301 迟到升级载荷进入 olderThanActive 分支，仍必须持久化链负水位线
            try await mA.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 1301, originalID: 1301,
                purchaseDate: t1, signedDate: Date(), expirationDate: tExp1, isUpgraded: true, ownershipType: .purchased
            ))) {}
            let cacheA = PurchaseCache(userDefaults: dA, config: cfgA)
            XCTAssertEqual(cacheA.getRawChainNegativeWatermarks()["stub.month|1|1301"]?.kind, .upgraded)
            // 完整空快照移除 1302 后重建 manager，重放未到期原始正交易 1301 必须被拒绝
            try await mA.refreshEntitlements(from: AsyncStream { $0.finish() })
            let rebuiltA = StoreKitManager(catalog: .stub, config: cfgA, purchaseCache: PurchaseCache(userDefaults: dA, config: cfgA))
            try await rebuiltA.deliverTransaction(.success(tx1301)) {}
            XCTAssertEqual(rebuiltA.proAccessState(), .none, "同链历史升级 1301 跨空快照与重建后绝不得复活（R10-P0-2A）")

            // (B) 退款水位线写入失败后插入同链新交易 300，重投退款 200 仍不得在水位线缺失时提前 finish
            let (sB, _) = makeIsolatedSuite()
            let dB = SelectiveDropDefaults(suiteName: sB)!
            defer { dB.removePersistentDomain(forName: sB) }
            let cfgB = StoreKitConfiguration(namespace: sB, maxOfflineGracePeriod: 3600, storeKitInitDelay: 3600)
            let mB = StoreKitManager(catalog: .stub, config: cfgB, purchaseCache: PurchaseCache(userDefaults: dB, config: cfgB))
            let bT1 = Date(timeIntervalSinceNow: -300)
            let bT2 = Date(timeIntervalSinceNow: -200)
            let bT3 = Date(timeIntervalSinceNow: -100)
            let bExp = Date(timeIntervalSinceNow: 3600)
            let tx100 = EntitlementTransaction(
                productID: "stub.month", productType: .autoRenewable, id: 100, originalID: 100,
                purchaseDate: bT1, signedDate: bT1, expirationDate: bExp, ownershipType: .purchased
            )
            let refund200 = EntitlementTransaction(
                productID: "stub.month", productType: .autoRenewable, id: 200, originalID: 100,
                purchaseDate: bT2, signedDate: bT2, expirationDate: bExp, revocationDate: Date(), ownershipType: .purchased
            )
            let tx300 = EntitlementTransaction(
                productID: "stub.month", productType: .autoRenewable, id: 300, originalID: 100,
                purchaseDate: bT3, signedDate: bT3, expirationDate: Date(timeIntervalSinceNow: 7200), ownershipType: .purchased
            )
            try await mB.deliverTransaction(.success(tx100)) {}
            dB.blockedKeys = [cfgB.chainNegativeWatermarksKey]
            do { try await mB.deliverTransaction(.success(refund200)) {}; XCTFail("Expected watermark fail 1") } catch {}
            // 保持故障，插入同链更新有效交易 300
            try await mB.deliverTransaction(.success(tx300)) {}
            // 再次投递退款 200（进入 olderThanActive），由于原始水位线键仍缺失 200，绝不得提前 finish
            let fin200Blocked = LockedBool()
            do {
                try await mB.deliverTransaction(.success(refund200)) { fin200Blocked.set(true) }
                XCTFail("Expected watermark fail 2 while chainNegativeWatermarksKey still blocked")
            } catch {}
            XCTAssertFalse(fin200Blocked.get(), "同链存在更新交易 300 时，水位线尚未落盘的历史退款 200 绝不得提前 finish（R10-P0-2B）")
            // 恢复写入后重投 200 成功并持久化原始水位线；清空离线缓存后重放旧正交易 100 仍被拒绝
            dB.blockedKeys = []
            let fin200OK = LockedBool()
            try await mB.deliverTransaction(.success(refund200)) { fin200OK.set(true) }
            XCTAssertTrue(fin200OK.get())
            XCTAssertEqual(PurchaseCache(userDefaults: dB, config: cfgB).getRawChainNegativeWatermarks()["stub.month|1|100"]?.id, 200)
            mB.clearOfflineCache()
            try await mB.deliverTransaction(.success(tx100)) {}
            XCTAssertEqual(mB.proAccessState(), .none)
        }

        // R10-P0-3 & R10-P2-2: 跨实例确认相同来源晋升 isPersistedInSharedStore（同时覆盖账本失败与反方向 activeTransactionVersionsKey 失败）
        for blockLedgerInRemoval in [true, false] {
            let (suite, _) = makeIsolatedSuite()
            let defaults = SelectiveDropDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, maxOfflineGracePeriod: 3600, storeKitInitDelay: 3600)
            let mA = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            let mB = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            let tBuy = Date(timeIntervalSinceNow: -200)
            let personal42 = EntitlementTransaction(
                productID: "stub.lifetime", productType: .nonConsumable, id: 42, originalID: 42,
                purchaseDate: tBuy, signedDate: tBuy, ownershipType: .purchased
            )
            let family1 = EntitlementTransaction(
                productID: "stub.lifetime", productType: .nonConsumable, id: 1, originalID: 1,
                purchaseDate: tBuy, signedDate: tBuy, ownershipType: .familyShared
            )
            try await mA.deliverTransaction(.success(personal42)) {}
            // 阻止账本（或反方向来源键）写入，由 B 交付家庭共享 1（B 持有未确认内存记录）
            defaults.blockedKeys = [blockLedgerInRemoval ? config.entitlementLedgerKey : config.activeTransactionVersionsKey]
            let finB1 = LockedBool()
            do { try await mB.deliverTransaction(.success(family1)) { finB1.set(true) }; XCTFail("Expected fail") } catch {}
            XCTAssertFalse(finB1.get())
            // 恢复写入，由 A 成功提交完全相同的家庭共享交易 1；B 不执行任何中间读取（直接覆盖 R11-P0-3）
            defaults.blockedKeys = []
            let finA1 = LockedBool()
            try await mA.deliverTransaction(.success(family1)) { finA1.set(true) }
            XCTAssertTrue(finA1.get())
            let cache = PurchaseCache(userDefaults: defaults, config: config)
            let ledgerAfterConfirm = try XCTUnwrap(cache.getEntitlementLedger())
            XCTAssertNotNil(ledgerAfterConfirm.sources["stub.lifetime|2|1"])
            XCTAssertNotNil(cache.getRawActiveSourceVersions()["stub.lifetime|2|1"])
            let nsAfterConfirm = cache.getRawNamespaceVersion()

            // 再次制造分键故障（正反方向各覆盖一次），A 完整扫描仅返回 42 排除 1
            defaults.blockedKeys = [blockLedgerInRemoval ? config.entitlementLedgerKey : config.activeTransactionVersionsKey]
            do {
                try await mA.refreshEntitlements(from: AsyncStream { c in
                    c.yield(.success(personal42))
                    c.finish()
                })
                XCTFail("Expected split-key failure")
            } catch {}
            XCTAssertEqual(cache.getRawNamespaceVersion(), nsAfterConfirm)
            XCTAssertNil(cache.getActiveSourceVersions()["stub.lifetime|2|1"], "故障期间对称交集必须已排除 1（R11-P2-3）")
            // 恢复写入，B 直接处理 42 的退款（此前未做任何中间读取）：必须立即淘汰 1 不得复活
            defaults.blockedKeys = []
            let finRefund42 = LockedBool()
            try await mB.deliverTransaction(.success(.init(
                productID: "stub.lifetime", productType: .nonConsumable, id: 42, originalID: 42,
                purchaseDate: tBuy, signedDate: Date(), revocationDate: Date(), ownershipType: .purchased
            ))) { finRefund42.set(true) }
            XCTAssertTrue(finRefund42.get())
            XCTAssertEqual(mB.proAccessState(), .none, "即使无中间读取，他方实例确认后又被完整快照排除的家庭共享来源绝不得复活（R11-P0-3 / R10-P0-3）")
            XCTAssertNil(cache.getRawActiveSourceVersions()["stub.lifetime|2|1"])
            let finalLedger = try XCTUnwrap(cache.getEntitlementLedger())
            XCTAssertTrue(finalLedger.sources.isEmpty)
            let rebuilt = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            XCTAssertEqual(rebuilt.proAccessState(), .none)
        }

        // R10-P0-4: 完整重置期间仅阻止 lastValidPurchasesKey 或 lifetimeEntitlementKey 删除，冷启动绝不得重新播种买断
        for blockedKeySelector in [0, 1] {
            let (suite, _) = makeIsolatedSuite()
            let defaults = SelectiveDropDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, maxOfflineGracePeriod: 3600, storeKitInitDelay: 3600)
            let m = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            try await m.deliverTransaction(.success(.init(
                productID: "stub.lifetime", productType: .nonConsumable, id: 42, originalID: 42,
                purchaseDate: Date(), ownershipType: .purchased
            ))) {}
            XCTAssertEqual(m.proAccessState(), .lifetime)
            defaults.blockedKeys = [blockedKeySelector == 0 ? config.lastValidPurchasesKey : config.lifetimeEntitlementKey]
            m.clearOfflineCache()
            defaults.blockedKeys = []
            let rebuilt = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            XCTAssertEqual(rebuilt.proAccessState(), .none, "重置时单键删除失败绝不得导致冷启动重新播种买断（R10-P0-4）")
        }

        // R10-P0-5: B 重置后交付新终身买断 43（A 尚未同步），A 随后读取并交付无关订阅绝不得覆盖删除 43
        do {
            let (suite, defaults) = makeIsolatedSuite()
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, maxOfflineGracePeriod: 3600, storeKitInitDelay: 3600)
            let mA = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            let mB = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            try await mA.deliverTransaction(.success(.init(
                productID: "stub.lifetime", productType: .nonConsumable, id: 42, originalID: 42,
                purchaseDate: Date(timeIntervalSinceNow: -200), ownershipType: .purchased
            ))) {}
            mB.clearOfflineCache()
            try await mB.deliverTransaction(.success(.init(
                productID: "stub.lifetime", productType: .nonConsumable, id: 43, originalID: 43,
                purchaseDate: Date(timeIntervalSinceNow: -10), ownershipType: .purchased
            ))) {}
            // A 尚未同步即读取状态：必须吸收 B 重置后的新买断 43
            XCTAssertEqual(mA.proAccessState(), .lifetime, "跨实例重置后另一实例新交付的买断 43 必须被旧实例 A 吸收（R10-P0-5）")
            // A 交付无关月订阅绝不得覆盖删除 43
            try await mA.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 901, originalID: 901,
                purchaseDate: Date(), expirationDate: Date(timeIntervalSinceNow: 3600), ownershipType: .purchased
            ))) {}
            let cache = PurchaseCache(userDefaults: defaults, config: config)
            XCTAssertTrue(cache.hasLifetimeEntitlement())
            let ledger = try XCTUnwrap(cache.getEntitlementLedger())
            XCTAssertTrue(ledger.hasLifetime)
            XCTAssertNotNil(ledger.sources["stub.lifetime|1|43"])
            let rebuilt = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            XCTAssertEqual(rebuilt.proAccessState(), .lifetime)
        }

        // R10-P1-1: 墓碑解除与有效来源吸收分两次同步到达，旧实例 A 仍必须退出 .revoked
        do {
            let (suite, _) = makeIsolatedSuite()
            let defaults = SelectiveDropDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, maxOfflineGracePeriod: 3600, storeKitInitDelay: 3600)
            let mA = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            let mB = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            let tBuy = Date(timeIntervalSinceNow: -300)
            let tS1 = Date(timeIntervalSinceNow: -200)
            let tS2 = Date(timeIntervalSinceNow: -10)
            let tExp = Date(timeIntervalSinceNow: 3600)
            try await mA.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 888, originalID: 888,
                purchaseDate: tBuy, signedDate: tBuy, expirationDate: tExp, ownershipType: .purchased
            ))) {}
            try await mA.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 888, originalID: 888,
                purchaseDate: tBuy, signedDate: tS1, expirationDate: tExp, revocationDate: tS1, ownershipType: .purchased
            ))) {}
            XCTAssertEqual(mA.subscriptionGroupStatus, .revoked)

            // 第一次：阻止 namespaceVersionKey，B 解除墓碑但版本未推进；A 同步仅移除本地墓碑，尚未吸收来源
            defaults.blockedKeys = [config.namespaceVersionKey]
            do {
                try await mB.refreshEntitlements(from: AsyncStream { c in
                    c.yield(.success(.init(
                        productID: "stub.month", productType: .autoRenewable, id: 888, originalID: 888,
                        purchaseDate: tBuy, signedDate: tS2, expirationDate: tExp, ownershipType: .purchased
                    )))
                    c.finish()
                })
                XCTFail("Expected namespaceVersionKey fail")
            } catch {}
            let step1Access = mA.proAccessState() // Step 1 sync: removes tombstone from A without false reset
            XCTAssertFalse(step1Access.grantsAccess, "第一次同步尚未吸收新来源，A 仍不得授予访问（R11-P2-3）")
            XCTAssertEqual(mA.subscriptionGroupStatus, .revoked, "普通提交 namespaceVersionKey 失败绝不得被误判为重置而提前清空 .revoked（R11-P0-5 / R11-P2-3）")

            // 第二次：恢复写入，B 成功提交 S2；A 再次同步吸收来源 888，必须退出 .revoked 返回 .offlineProtected
            defaults.blockedKeys = []
            try await mB.refreshEntitlements(from: AsyncStream { c in
                c.yield(.success(.init(
                    productID: "stub.month", productType: .autoRenewable, id: 888, originalID: 888,
                    purchaseDate: tBuy, signedDate: tS2, expirationDate: tExp, ownershipType: .purchased
                )))
                c.finish()
            })
            XCTAssertEqual(mA.proAccessState(), .offlineProtected, "墓碑解除与来源吸收分两步同步时 A 不得残留 .revoked（R10-P1-1）")
        }

        // R10-P1-2: 升级交易仅阻止 namespaceVersionKey 后重建实例，保持故障重投绝不得提前 finish，恢复后必须补齐原始版本键
        do {
            let (suite, _) = makeIsolatedSuite()
            let defaults = SelectiveDropDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, maxOfflineGracePeriod: 3600, storeKitInitDelay: 3600)
            let m1 = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            let tBuy = Date(timeIntervalSinceNow: -100)
            let tExp = Date(timeIntervalSinceNow: 3600)
            try await m1.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 1311, originalID: 1311,
                purchaseDate: tBuy, expirationDate: tExp, ownershipType: .purchased
            ))) {}
            let cache = PurchaseCache(userDefaults: defaults, config: config)
            let nsBefore = cache.getRawNamespaceVersion()
            let upgradeTx = EntitlementTransaction(
                productID: "stub.month", productType: .autoRenewable, id: 1311, originalID: 1311,
                purchaseDate: tBuy, expirationDate: tExp, isUpgraded: true, ownershipType: .purchased
            )
            defaults.blockedKeys = [config.namespaceVersionKey]
            do { try await m1.deliverTransaction(.success(upgradeTx)) {}; XCTFail("Expected ns fail 1") } catch {}
            // 重建 manager（清空 pendingPersistenceByID），保持故障重投
            let m2 = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            let finBlocked = LockedBool()
            do { try await m2.deliverTransaction(.success(upgradeTx)) { finBlocked.set(true) }; XCTFail("Expected ns fail 2") } catch {}
            XCTAssertFalse(finBlocked.get(), "重建实例后若原始 namespaceVersion 滞后于账本，升级交易绝不得提前 finish（R10-P1-2）")
            defaults.blockedKeys = []
            let finOK = LockedBool()
            try await m2.deliverTransaction(.success(upgradeTx)) { finOK.set(true) }
            XCTAssertTrue(finOK.get())
            XCTAssertGreaterThan(cache.getRawNamespaceVersion(), nsBefore)
        }

        // R10-P1-3 & R10-P2-2: revokedReversalsKey 写入失败后，恢复写入再次提交 S2 必须补写原始解除键并正常 finish
        do {
            let (suite, _) = makeIsolatedSuite()
            let defaults = SelectiveDropDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, maxOfflineGracePeriod: 3600, storeKitInitDelay: 3600)
            let m = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            let tBuy = Date(timeIntervalSinceNow: -300)
            let tS1 = Date(timeIntervalSinceNow: -200)
            let tS2 = Date(timeIntervalSinceNow: -10)
            let tExp = Date(timeIntervalSinceNow: 3600)
            try await m.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 891, originalID: 891,
                purchaseDate: tBuy, signedDate: tBuy, expirationDate: tExp, ownershipType: .purchased
            ))) {}
            try await m.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 891, originalID: 891,
                purchaseDate: tBuy, signedDate: tS1, expirationDate: tExp, revocationDate: tS1, ownershipType: .purchased
            ))) {}
            let s2Tx = EntitlementTransaction(
                productID: "stub.month", productType: .autoRenewable, id: 891, originalID: 891,
                purchaseDate: tBuy, signedDate: tS2, expirationDate: tExp, ownershipType: .purchased
            )
            defaults.blockedKeys = [config.revokedReversalsKey]
            do {
                try await m.refreshEntitlements(from: AsyncStream { c in
                    c.yield(.success(s2Tx))
                    c.finish()
                })
                XCTFail("Expected revokedReversalsKey fail")
            } catch {}
            let cache = PurchaseCache(userDefaults: defaults, config: config)
            XCTAssertNil(cache.getRawRevokedReversals()[891])
            // 恢复写入后，同一实例交付 S2 必须补写原始 revokedReversalsKey 并成功 finish
            defaults.blockedKeys = []
            let finS2 = LockedBool()
            try await m.deliverTransaction(.success(s2Tx)) { finS2.set(true) }
            XCTAssertTrue(finS2.get(), "恢复 revokedReversalsKey 写入后重试 S2 必须补写原始解除键并正常 finish（R10-P1-3）")
            XCTAssertNotNil(cache.getRawRevokedReversals()[891])
            let rebuilt = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            XCTAssertEqual(rebuilt.proAccessState(), .offlineProtected)
        }

        // R10-P1-4: 来源替换后，后续仅返回旧月订阅 A（willAutoRenew=false）的非匹配组状态绝不得污染新订阅 B
        do {
            let (suite, defaults) = makeIsolatedSuite()
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, maxOfflineGracePeriod: 3600, storeKitInitDelay: 3600)
            let m = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            let tBuyA = Date(timeIntervalSinceNow: -200)
            let tExpA = Date(timeIntervalSinceNow: 3600)
            try await m.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 1001, originalID: 1001,
                purchaseDate: tBuyA, signedDate: tBuyA, expirationDate: tExpA, ownershipType: .purchased
            ))) {}
            try await m.refreshEntitlements(from: AsyncStream { c in
                c.yield(.success(.init(
                    productID: "stub.year", productType: .autoRenewable, id: 2002, originalID: 2002,
                    purchaseDate: Date(), signedDate: Date(), expirationDate: Date(timeIntervalSinceNow: 86400 * 30), ownershipType: .purchased
                )))
                c.finish()
            })
            XCTAssertEqual(m.userStatus, .activeSubscriber)
            // 后续迟到组状态仅返回已移除的月订阅 A (.subscribed, willAutoRenew=false)
            m.applyVerifiedSubscriptionStatusSnapshots([
                .init(
                    productID: "stub.month", id: 1001, originalID: 1001, ownershipType: .purchased,
                    purchaseDate: tBuyA, expirationDate: tExpA, signedDate: Date(),
                    revocationDate: nil, renewalState: .subscribed, renewalInfoVerified: true,
                    renewalInfoSignedDate: Date(), willAutoRenew: false, gracePeriodExpirationDate: nil
                )
            ])
            XCTAssertEqual(m.userStatus, .activeSubscriber, "非匹配来源的组状态绝不得污染当前主要活跃订阅的续订意图（R10-P1-4）")
        }

        // R10-P1-5: 跨实例重置后，新发起的静默刷新绝不得加入重置前挂起的共享扫描 R1
        do {
            let (suite, defaults) = makeIsolatedSuite()
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, foregroundCheckInterval: 0, foregroundRefundCheckInterval: 0, storeKitInitDelay: 3600)
            let service = ControlledEntitlementsService(maxExpectedStreams: 2)
            let mA = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config), storeKitService: service)
            let mB = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))

            let r1 = Task { await mA.handleAppWillEnterForeground() }
            await service.waitUntilStreamCount(1)

            // B 重置共享缓存，随后 A 发起新的静默刷新 R2（绝不得复用旧流 0，必须开启独立新流 1）
            mB.clearOfflineCache()
            let r2 = Task { await mA.handleAppWillEnterForeground() }
            await service.waitUntilStreamCount(2)
            let streamCount = await service.streamCallCount()
            XCTAssertEqual(streamCount, 2, "重置后的新等待者必须独立建流，绝不得加入重置前的共享扫描 R1（R10-P1-5）")

            // 仅结束新流 1（保持旧流 0 挂起），R2 必须能立即独立完成！
            await service.finishStream(at: 1)
            await awaitTaskWithTimeout(r2, timeoutSeconds: 2.0, message: "重置后新刷新 R2 不得被旧流 R1 阻塞（R10-P1-5）") {
                await service.finishAllStreams()
            }
            await service.finishAllStreams()
            await awaitTaskWithTimeout(r1, timeoutSeconds: 2.0, message: "旧刷新 R1 在流结束后必须退出") {
                r1.cancel()
                await service.finishAllStreams()
            }
        }

        // R10-P1-6: 空快照后经部分扫描持久化有效订阅 S，再经交易监听重投 S 必须补齐账本 lastSubscriptionValidationTime
        do {
            let (suite, defaults) = makeIsolatedSuite()
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, maxOfflineGracePeriod: 3600, storeKitInitDelay: 3600)
            let m = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            // 1) 空完整快照：原始验证时间非空，账本 lastSubscriptionValidationTime 为 nil
            try await m.refreshEntitlements(from: AsyncStream { $0.finish() })
            let cache = PurchaseCache(userDefaults: defaults, config: config)
            XCTAssertNotNil(cache.getLastValidationTime())
            let ledgerAfterEmpty = try XCTUnwrap(cache.getEntitlementLedger(), "空完整快照后账本必须存在（R11-P2-3）")
            XCTAssertNil(ledgerAfterEmpty.lastSubscriptionValidationTime)

            // 2) 部分扫描：含有效订阅 S 与一个未验证条目，S 落盘但账本验证时间仍为 nil
            let subS = EntitlementTransaction(
                productID: "stub.month", productType: .autoRenewable, id: 1606, originalID: 1606,
                purchaseDate: Date(timeIntervalSinceNow: -60), signedDate: Date(timeIntervalSinceNow: -60),
                expirationDate: Date(timeIntervalSinceNow: 3600), ownershipType: .purchased
            )
            do {
                try await m.refreshEntitlements(from: AsyncStream { c in
                    c.yield(.success(subS))
                    c.yield(.failure(StoreError.failedVerification))
                    c.finish()
                })
                XCTFail("Expected partial scan failedVerification")
            } catch StoreError.failedVerification {
                // expected
            } catch {
                XCTFail("Expected StoreError.failedVerification, got \(error)")
            }
            let ledgerAfterPartial = try XCTUnwrap(cache.getEntitlementLedger(), "部分扫描后账本必须存在（R11-P2-3）")
            XCTAssertNil(ledgerAfterPartial.lastSubscriptionValidationTime)

            // 3) 交易监听正式交付完全相同的 S：绝不得因原始验证时间非空而跳过账本验证时间提交
            let finS = LockedBool()
            try await m.deliverTransaction(.success(subS)) { finS.set(true) }
            XCTAssertTrue(finS.get())
            let ledgerAfterDeliver = try XCTUnwrap(cache.getEntitlementLedger())
            XCTAssertNotNil(ledgerAfterDeliver.lastSubscriptionValidationTime, "部分扫描后正式交付订阅必须提交账本验证时间（R10-P1-6）")
            let rebuilt = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            XCTAssertEqual(rebuilt.proAccessState(), .offlineProtected)
        }

        // R10-P1-7: 跨实例重置前启动的异步组状态查询不得发布旧 Win-Back 资格或写回旧宽限，但仍持久化已验证退款墓碑
        do {
            let (suite, defaults) = makeIsolatedSuite()
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, maxOfflineGracePeriod: 3600, storeKitInitDelay: 3600)
            let mA = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            let mB = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))

            let gate = DeterministicAsyncGate()
            let tBuy = Date(timeIntervalSinceNow: -600)
            let tExp = Date(timeIntervalSinceNow: -60)
            mA.testGroupStatusGroupsOverride = ["groupA"]
            mA.testGroupStatusFetcherOverride = { _ in
                await gate.enterAndWait()
                return .init(
                    snapshots: [
                        .init(
                            productID: "stub.month", id: 1701, originalID: 1701, ownershipType: .purchased,
                            purchaseDate: tBuy, expirationDate: tExp, signedDate: Date(),
                            revocationDate: nil, renewalState: .inGracePeriod, renewalInfoVerified: true,
                            renewalInfoSignedDate: Date(), willAutoRenew: true, gracePeriodExpirationDate: Date(timeIntervalSinceNow: 1800)
                        ),
                        .init(
                            productID: "stub.year", id: 1702, originalID: 1702, ownershipType: .purchased,
                            purchaseDate: tBuy, expirationDate: tExp, signedDate: Date(),
                            revocationDate: Date(), renewalState: .revoked, renewalInfoVerified: false,
                            willAutoRenew: nil, gracePeriodExpirationDate: nil
                        )
                    ],
                    winBackOfferIDs: ["winback.stale.pre_reset"]
                )
            }
            let queryTask = Task { await mA.updateSubscriptionGroupStatus() }
            await gate.waitEntered()

            // B 跨实例重置缓存，A 同步清空旧状态，然后释放挂起的重置前查询
            mB.clearOfflineCache()
            XCTAssertEqual(mA.proAccessState(), .none)
            await gate.release()
            await awaitTaskWithTimeout(queryTask, timeoutSeconds: 2.0, message: "组状态查询应在释放后完成") {
                await gate.release()
            }

            XCTAssertTrue(mA.eligibleWinBackOfferIDs.isEmpty, "跨实例重置前启动的组状态查询绝不得发布旧 Win-Back 资格（R10-P1-7）")
            let cache = PurchaseCache(userDefaults: defaults, config: config)
            XCTAssertNil(cache.getKnownGraceDeadlines()[1701], "跨实例重置前启动的组状态查询绝不得写回已被清理的旧宽限证据（R10-P1-7）")
            XCTAssertTrue(cache.getRawRevokedTransactionIDs().contains(1702), "跨实例重置后已验证交易本身的退款墓碑仍应持久化（R10-P1-7）")
        }

        // R10-P1-8: 排队中的签名请求 B 被取消后必须立即返回 CancellationError，绝不阻塞等待挂起的前序请求 A
        do {
            final class BlockingSigner: PromotionalOfferSigning, @unchecked Sendable {
                let activeCount = LockedInt()
                let maxConcurrent = LockedInt()
                let bExecuted = LockedBool()
                func signingInfo(for _: Product, offer _: Product.SubscriptionOffer) async throws -> PromotionalOfferSignature {
                    throw StoreError.offerNotAvailable
                }
            }
            let (suite, defaults) = makeIsolatedSuite()
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, storeKitInitDelay: 3600)
            let signer = BlockingSigner()
            let m = StoreKitManager(
                catalog: .stub, config: config,
                purchaseCache: PurchaseCache(userDefaults: defaults, config: config),
                promotionalOfferSigner: signer
            )
            let gateA = DeterministicAsyncGate()
            let taskA = Task {
                try await m.runSerializedWithCurrentSigner { _ in
                    let nowActive = signer.activeCount.incAndGet()
                    signer.maxConcurrent.setMax(nowActive)
                    await gateA.enterAndWait()
                    signer.activeCount.dec()
                    return "A"
                }
            }
            await gateA.waitEntered()

            // 使用确定性入队屏障：确认 B 确已进入等待队列后再取消（消除固定休眠与提前取消误通过，R11-P2-2）
            let bEnteredQueue = LockedBool()
            StoreKitManager.setTestOnSignerQueuedHook {
                bEnteredQueue.set(true)
            }
            defer { StoreKitManager.setTestOnSignerQueuedHook(nil) }

            let taskB = Task<String, Error> {
                try await m.runSerializedWithCurrentSigner { _ in
                    signer.bExecuted.set(true)
                    return "B"
                }
            }
            await assertWaitUntil(timeoutSeconds: 2.0, "必须确定性观察到 B 已进入签名器等待队列（R11-P2-2）") {
                bEnteredQueue.get()
            }
            StoreKitManager.setTestOnSignerQueuedHook(nil)

            taskB.cancel()
            let bOutcome = LockedBool()
            let bWaitTask = Task {
                do {
                    _ = try await taskB.value
                } catch is CancellationError {
                    bOutcome.set(true)
                } catch {}
            }
            await awaitTaskWithTimeout(bWaitTask, timeoutSeconds: 2.0, message: "取消排队中的签名请求 B 时绝不得阻塞等待前序请求 A 完成（R10-P1-8 / R11-P2-2）") {
                await gateA.release()
            }
            XCTAssertTrue(bOutcome.get(), "被取消的排队请求 B 必须抛出 CancellationError（R10-P1-8）")
            XCTAssertFalse(signer.bExecuted.get(), "已取消的排队请求 B 绝不得进入签名器执行")

            // 释放 A，确认 A 在有界时间内正常完成且全程严格串行（R11-P2-1）
            await gateA.release()
            let resABox = LockedStringBox()
            let waitA = Task {
                if let res = try? await taskA.value {
                    resABox.set(res)
                }
            }
            await awaitTaskWithTimeout(waitA, timeoutSeconds: 2.0, message: "释放 A 后 taskA 必须在有界时间内完成（R11-P2-1）") {
                taskA.cancel()
            }
            XCTAssertEqual(resABox.get(), "A")
            XCTAssertEqual(signer.maxConcurrent.get(), 1)
        }
    }

    @MainActor
    func testRound11ClosureRegressionGuards() async throws {
        // R11-P0-1A: 同批次冲突（.inGracePeriod R2 vs .expired R3>R2），两种顺序均必须由 R3 .expired 胜出
        for reverseOrder in [false, true] {
            let (suite, defaults) = makeIsolatedSuite()
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, maxOfflineGracePeriod: 3600, storeKitInitDelay: 3600)
            let m = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            let tBuy = Date(timeIntervalSinceNow: -600)
            let tExp = Date(timeIntervalSinceNow: -60)
            let tX1 = Date(timeIntervalSinceNow: -50)
            let tR2 = Date(timeIntervalSinceNow: -20)
            let tR3 = Date(timeIntervalSinceNow: -5)
            let tD1 = Date(timeIntervalSinceNow: 1800)

            try await m.refreshEntitlements(from: AsyncStream { c in
                c.yield(.success(.init(
                    productID: "stub.month", productType: .autoRenewable, id: 1611, originalID: 1611,
                    purchaseDate: tBuy, signedDate: tX1, expirationDate: tExp, ownershipType: .purchased
                )))
                c.finish()
            })
            let graceSnap = StoreKitManager.VerifiedSubscriptionStatusSnapshot(
                productID: "stub.month", id: 1611, originalID: 1611, ownershipType: .purchased,
                purchaseDate: tBuy, expirationDate: tExp, signedDate: tX1,
                revocationDate: nil, renewalState: .inGracePeriod, renewalInfoVerified: true,
                renewalInfoSignedDate: tR2, willAutoRenew: true, gracePeriodExpirationDate: tD1
            )
            let expiredSnap = StoreKitManager.VerifiedSubscriptionStatusSnapshot(
                productID: "stub.month", id: 1611, originalID: 1611, ownershipType: .purchased,
                purchaseDate: tBuy, expirationDate: tExp, signedDate: tX1,
                revocationDate: nil, renewalState: .expired, renewalInfoVerified: true,
                renewalInfoSignedDate: tR3, willAutoRenew: false, gracePeriodExpirationDate: nil
            )
            m.applyVerifiedSubscriptionStatusSnapshots(reverseOrder ? [expiredSnap, graceSnap] : [graceSnap, expiredSnap])
            XCTAssertEqual(m.proAccessState(), .none, "同批次中更新续订签名 R3 > R2 的 .expired 必须在任意输入顺序下撤销宽限（R11-P0-1A）")
        }

        // R11-P0-1B: 全新 manager 先收到无宽限 .inBillingRetryPeriod，随后部分扫描返回同一过期交易，绝不得建立推断宽限
        do {
            let (suite, defaults) = makeIsolatedSuite()
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, maxOfflineGracePeriod: 3600, storeKitInitDelay: 3600)
            let m = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            let tBuy = Date(timeIntervalSinceNow: -600)
            let tExp = Date(timeIntervalSinceNow: -60)
            let tR2 = Date(timeIntervalSinceNow: -10)
            m.applyVerifiedSubscriptionStatusSnapshots([
                .init(
                    productID: "stub.month", id: 1615, originalID: 1615, ownershipType: .purchased,
                    purchaseDate: tBuy, expirationDate: tExp, signedDate: tBuy,
                    revocationDate: nil, renewalState: .inBillingRetryPeriod, renewalInfoVerified: true,
                    renewalInfoSignedDate: tR2, willAutoRenew: true, gracePeriodExpirationDate: nil
                )
            ])
            do {
                try await m.refreshEntitlements(from: AsyncStream { c in
                    c.yield(.success(.init(
                        productID: "stub.month", productType: .autoRenewable, id: 1615, originalID: 1615,
                        purchaseDate: tBuy, signedDate: tBuy, expirationDate: tExp, ownershipType: .purchased
                    )))
                    c.yield(.failure(StoreError.failedVerification))
                    c.finish()
                })
            } catch StoreError.failedVerification {}
            XCTAssertEqual(m.proAccessState(), .none, "先收到无宽限 .inBillingRetryPeriod 后，部分扫描绝不得建立推断宽限（R11-P0-1B）")
        }

        // R11-P0-1C: 同链新交易 ID 1612 的宽限状态绝不得污染旧交易 1611 的宽限截止时间与续订签名
        do {
            let (suite, defaults) = makeIsolatedSuite()
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, maxOfflineGracePeriod: 3600, storeKitInitDelay: 3600)
            let m = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            let tBuy1 = Date(timeIntervalSinceNow: -600)
            let tExp1 = Date(timeIntervalSinceNow: -60)
            let tR1 = Date(timeIntervalSinceNow: -50)
            let tD1 = Date(timeIntervalSinceNow: 300)
            let tR2 = Date(timeIntervalSinceNow: -10)
            let tD2 = Date(timeIntervalSinceNow: 3600)

            try await m.refreshEntitlements(from: AsyncStream { c in
                c.yield(.success(.init(
                    productID: "stub.month", productType: .autoRenewable, id: 1611, originalID: 1611,
                    purchaseDate: tBuy1, signedDate: tBuy1, expirationDate: tExp1, ownershipType: .purchased
                )))
                c.finish()
            })
            m.applyVerifiedSubscriptionStatusSnapshots([
                .init(
                    productID: "stub.month", id: 1611, originalID: 1611, ownershipType: .purchased,
                    purchaseDate: tBuy1, expirationDate: tExp1, signedDate: tBuy1,
                    revocationDate: nil, renewalState: .inGracePeriod, renewalInfoVerified: true,
                    renewalInfoSignedDate: tR1, willAutoRenew: true, gracePeriodExpirationDate: tD1
                )
            ])
            // 收到同链新交易 ID 1612 的宽限 D2/R2
            m.applyVerifiedSubscriptionStatusSnapshots([
                .init(
                    productID: "stub.month", id: 1612, originalID: 1611, ownershipType: .purchased,
                    purchaseDate: Date(timeIntervalSinceNow: -30), expirationDate: Date(timeIntervalSinceNow: -5), signedDate: Date(timeIntervalSinceNow: -5),
                    revocationDate: nil, renewalState: .inGracePeriod, renewalInfoVerified: true,
                    renewalInfoSignedDate: tR2, willAutoRenew: true, gracePeriodExpirationDate: tD2
                )
            ])
            let cache = PurchaseCache(userDefaults: defaults, config: config)
            let src1611 = try XCTUnwrap(cache.getRawActiveSourceVersions()["stub.month|1|1611"])
            XCTAssertEqual(src1611.id, 1611)
            XCTAssertEqual(try XCTUnwrap(src1611.gracePeriodExpirationDate).timeIntervalSince1970, tD1.timeIntervalSince1970, accuracy: 0.01, "同链新交易 1612 绝不得用 D2 污染 1611 的宽限截止时间（R11-P0-1C）")
            XCTAssertEqual(try XCTUnwrap(src1611.graceVerifiedSignedDate).timeIntervalSince1970, tR1.timeIntervalSince1970, accuracy: 0.01)
        }

        // R11-P0-2A & P0-2B: 同 ID 迟到升级（X1 < X2）分次交付必须立即撤销授权；后续同链其他交易退款解除不得抹除历史升级 1301
        do {
            let (sA, dA) = makeIsolatedSuite()
            defer { dA.removePersistentDomain(forName: sA) }
            let cfgA = StoreKitConfiguration(namespace: sA, maxOfflineGracePeriod: 3600, storeKitInitDelay: 3600)
            let mA = StoreKitManager(catalog: .stub, config: cfgA, purchaseCache: PurchaseCache(userDefaults: dA, config: cfgA))
            let tBuy = Date(timeIntervalSinceNow: -100)
            let tExp = Date(timeIntervalSinceNow: 3600)
            let tX1 = Date(timeIntervalSinceNow: -80)
            let tX2 = Date(timeIntervalSinceNow: -10)
            try await mA.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 3, originalID: 3,
                purchaseDate: tBuy, signedDate: tX2, expirationDate: tExp, ownershipType: .purchased
            ))) {}
            XCTAssertTrue(mA.proAccessState().grantsAccess)
            try await mA.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 3, originalID: 3,
                purchaseDate: tBuy, signedDate: tX1, expirationDate: tExp, isUpgraded: true, ownershipType: .purchased
            ))) {}
            XCTAssertEqual(mA.proAccessState(), .none, "同 ID 迟到升级交易（X1 < X2）分次交付必须与批次语义一致立即撤销授权（R11-P0-2A）")
            let rebuiltA = StoreKitManager(catalog: .stub, config: cfgA, purchaseCache: PurchaseCache(userDefaults: dA, config: cfgA))
            XCTAssertEqual(rebuiltA.proAccessState(), .none)

            // (B) 1301 升级 -> 1302 退款 -> 1302 合法解除退款 -> 空快照 -> 重建 -> 重放 1301 仍被拒绝
            let (sB, dB) = makeIsolatedSuite()
            defer { dB.removePersistentDomain(forName: sB) }
            let cfgB = StoreKitConfiguration(namespace: sB, maxOfflineGracePeriod: 3600, storeKitInitDelay: 3600)
            let mB = StoreKitManager(catalog: .stub, config: cfgB, purchaseCache: PurchaseCache(userDefaults: dB, config: cfgB))
            let t1 = Date(timeIntervalSinceNow: -300)
            let t2 = Date(timeIntervalSinceNow: -200)
            let tRev = Date(timeIntervalSinceNow: -100)
            let tRevS2 = Date(timeIntervalSinceNow: -10)
            let tx1301 = EntitlementTransaction(
                productID: "stub.month", productType: .autoRenewable, id: 1301, originalID: 1301,
                purchaseDate: t1, signedDate: t1, expirationDate: tExp, ownershipType: .purchased
            )
            try await mB.deliverTransaction(.success(tx1301)) {}
            try await mB.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 1302, originalID: 1301,
                purchaseDate: t2, signedDate: t2, expirationDate: Date(timeIntervalSinceNow: 7200), ownershipType: .purchased
            ))) {}
            try await mB.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 1301, originalID: 1301,
                purchaseDate: t1, signedDate: t1, expirationDate: tExp, isUpgraded: true, ownershipType: .purchased
            ))) {}
            // 退款 1302 后再以 S2 解除 1302 退款，随后提交空快照并重建
            try await mB.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 1302, originalID: 1301,
                purchaseDate: t2, signedDate: tRev, expirationDate: Date(timeIntervalSinceNow: 7200), revocationDate: tRev, ownershipType: .purchased
            ))) {}
            try await mB.refreshEntitlements(from: AsyncStream { c in
                c.yield(.success(.init(
                    productID: "stub.month", productType: .autoRenewable, id: 1302, originalID: 1301,
                    purchaseDate: t2, signedDate: tRevS2, expirationDate: Date(timeIntervalSinceNow: 7200), ownershipType: .purchased
                )))
                c.finish()
            })
            try await mB.refreshEntitlements(from: AsyncStream { $0.finish() })
            let rebuiltB = StoreKitManager(catalog: .stub, config: cfgB, purchaseCache: PurchaseCache(userDefaults: dB, config: cfgB))
            try await rebuiltB.deliverTransaction(.success(tx1301)) {}
            XCTAssertEqual(rebuiltB.proAccessState(), .none, "1302 退款解除绝不得抹除独立持久化的 1301 升级事实（R11-P0-2B）")
        }

        // R11-P0-4: 本实例调用 clearOfflineCache() 期间挂起的组状态查询返回已验证退款，仍必须持久化墓碑阻止旧正交易重放
        do {
            let (suite, defaults) = makeIsolatedSuite()
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, maxOfflineGracePeriod: 3600, storeKitInitDelay: 3600)
            let mA = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            let tBuy = Date(timeIntervalSinceNow: -200)
            let tExp = Date(timeIntervalSinceNow: 3600)
            let positive1702 = EntitlementTransaction(
                productID: "stub.year", productType: .autoRenewable, id: 1702, originalID: 1702,
                purchaseDate: tBuy, signedDate: tBuy, expirationDate: tExp, ownershipType: .purchased
            )
            try await mA.deliverTransaction(.success(positive1702)) {}

            let gate = DeterministicAsyncGate()
            mA.testGroupStatusGroupsOverride = ["groupA"]
            mA.testGroupStatusFetcherOverride = { _ in
                await gate.enterAndWait()
                return .init(
                    snapshots: [
                        .init(
                            productID: "stub.year", id: 1702, originalID: 1702, ownershipType: .purchased,
                            purchaseDate: tBuy, expirationDate: tExp, signedDate: Date(),
                            revocationDate: Date(), renewalState: .revoked, renewalInfoVerified: false,
                            willAutoRenew: nil, gracePeriodExpirationDate: nil
                        )
                    ],
                    winBackOfferIDs: ["winback.stale.local_reset"]
                )
            }
            let queryTask = Task { await mA.updateSubscriptionGroupStatus() }
            await gate.waitEntered()

            // 本实例调用 clearOfflineCache()，再释放挂起的查询
            mA.clearOfflineCache()
            await gate.release()
            await awaitTaskWithTimeout(queryTask, timeoutSeconds: 2.0, message: "本地重置后挂起组查询应退出") {
                await gate.release()
            }
            XCTAssertTrue(mA.eligibleWinBackOfferIDs.isEmpty)
            // 重投退款前的正交易 1702 必须被拒绝
            try await mA.deliverTransaction(.success(positive1702)) {}
            XCTAssertFalse(mA.proAccessState().grantsAccess, "本实例 clearOfflineCache() 期间到达的已验证退款仍须落盘墓碑阻止旧正交易重放（R11-P0-4）")
        }

        // R11-P0-5: 普通完整快照仅阻止 namespaceVersionKey 写入，绝不得被误判为完整重置而丢失买断 42
        do {
            let (suite, _) = makeIsolatedSuite()
            let defaults = SelectiveDropDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, maxOfflineGracePeriod: 3600, storeKitInitDelay: 3600)
            let m = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            let tx42 = EntitlementTransaction(
                productID: "stub.lifetime", productType: .nonConsumable, id: 42, originalID: 42,
                purchaseDate: Date(timeIntervalSinceNow: -100), signedDate: Date(timeIntervalSinceNow: -100), ownershipType: .purchased
            )
            try await m.deliverTransaction(.success(tx42)) {}
            XCTAssertEqual(m.proAccessState(), .lifetime)

            defaults.blockedKeys = [config.namespaceVersionKey]
            do {
                try await m.refreshEntitlements(from: AsyncStream { c in
                    c.yield(.success(tx42))
                    c.finish()
                })
                XCTFail("Expected namespaceVersionKey fail")
            } catch {}
            defaults.blockedKeys = []
            XCTAssertEqual(m.proAccessState(), .lifetime, "普通完整快照 namespaceVersionKey 失败绝不得误判为完整重置而丢失买断（R11-P0-5）")
            let rebuilt = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            XCTAssertEqual(rebuilt.proAccessState(), .lifetime, "冷启动重建同样不得将普通提交失败误判为完整重置（R11-P0-5）")
        }

        // R11-P1-1: 重建后保持 activeTransactionVersionsKey 或 entitlementLedgerKey 阻塞，重投升级交易绝不得提前 finish
        for blockRawSource in [true, false] {
            let (suite, _) = makeIsolatedSuite()
            let defaults = SelectiveDropDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, maxOfflineGracePeriod: 3600, storeKitInitDelay: 3600)
            let m1 = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            let tBuy = Date(timeIntervalSinceNow: -100)
            let tExp = Date(timeIntervalSinceNow: 3600)
            try await m1.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 1321, originalID: 1321,
                purchaseDate: tBuy, expirationDate: tExp, ownershipType: .purchased
            ))) {}
            let upgradeTx = EntitlementTransaction(
                productID: "stub.month", productType: .autoRenewable, id: 1321, originalID: 1321,
                purchaseDate: tBuy, expirationDate: tExp, isUpgraded: true, ownershipType: .purchased
            )
            defaults.blockedKeys = [blockRawSource ? config.activeTransactionVersionsKey : config.entitlementLedgerKey]
            do { try await m1.deliverTransaction(.success(upgradeTx)) {}; XCTFail("Expected fail 1") } catch {}
            let m2 = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            let finRebuilt = LockedBool()
            do { try await m2.deliverTransaction(.success(upgradeTx)) { finRebuilt.set(true) }; XCTFail("Expected fail after rebuild") } catch {}
            XCTAssertFalse(finRebuilt.get(), "重建后磁盘仍残留未删来源时绝不得提前 finish（R11-P1-1）")
            defaults.blockedKeys = []
            let finOK = LockedBool()
            try await m2.deliverTransaction(.success(upgradeTx)) { finOK.set(true) }
            XCTAssertTrue(finOK.get())
            let cache = PurchaseCache(userDefaults: defaults, config: config)
            XCTAssertTrue(cache.getRawActiveSourceVersions().isEmpty)
            let finalLedger = try XCTUnwrap(cache.getEntitlementLedger())
            XCTAssertTrue(finalLedger.sources.isEmpty)
        }

        // R11-P1-2: 撤销解除期间阻止 revokedTransactionIDsKey 或 revokedTransactionMetaKey 删除，恢复后重投 S2 必须能正常解除待办并 finish
        for blockIDsKey in [true, false] {
            let (suite, _) = makeIsolatedSuite()
            let defaults = SelectiveDropDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, maxOfflineGracePeriod: 3600, storeKitInitDelay: 3600)
            let m = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            let tBuy = Date(timeIntervalSinceNow: -300)
            let tS1 = Date(timeIntervalSinceNow: -200)
            let tS2 = Date(timeIntervalSinceNow: -10)
            let tExp = Date(timeIntervalSinceNow: 3600)
            try await m.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 892, originalID: 892,
                purchaseDate: tBuy, signedDate: tBuy, expirationDate: tExp, ownershipType: .purchased
            ))) {}
            try await m.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 892, originalID: 892,
                purchaseDate: tBuy, signedDate: tS1, expirationDate: tExp, revocationDate: tS1, ownershipType: .purchased
            ))) {}
            let s2Tx = EntitlementTransaction(
                productID: "stub.month", productType: .autoRenewable, id: 892, originalID: 892,
                purchaseDate: tBuy, signedDate: tS2, expirationDate: tExp, ownershipType: .purchased
            )
            defaults.blockedKeys = [blockIDsKey ? config.revokedTransactionIDsKey : config.revokedTransactionMetaKey]
            do {
                try await m.refreshEntitlements(from: AsyncStream { c in
                    c.yield(.success(s2Tx))
                    c.finish()
                })
                XCTFail("Expected tombstone delete fail")
            } catch {}
            defaults.blockedKeys = []
            let finS2 = LockedBool()
            try await m.deliverTransaction(.success(s2Tx)) { finS2.set(true) }
            XCTAssertTrue(finS2.get(), "撤销墓碑删除恢复后重投 S2 必须能解除 .tombstones 待办并 finish（R11-P1-2）")
            let cache = PurchaseCache(userDefaults: defaults, config: config)
            XCTAssertFalse(cache.getRawRevokedTransactionIDs().contains(892))
            XCTAssertNil(cache.getRawRevokedTransactionMeta()[892])
        }

        // R11-P1-3A & P1-3B: (A) 新复购交易 ID 889 使旧实例 A 退出 .revoked；(B) 合法解除后旧组状态 S1 不得重新写入墓碑导致冷启动误拒
        do {
            // (A)
            let (sA, dA) = makeIsolatedSuite()
            defer { dA.removePersistentDomain(forName: sA) }
            let cfgA = StoreKitConfiguration(namespace: sA, maxOfflineGracePeriod: 3600, storeKitInitDelay: 3600)
            let mA = StoreKitManager(catalog: .stub, config: cfgA, purchaseCache: PurchaseCache(userDefaults: dA, config: cfgA))
            let mB = StoreKitManager(catalog: .stub, config: cfgA, purchaseCache: PurchaseCache(userDefaults: dA, config: cfgA))
            let tBuy = Date(timeIntervalSinceNow: -200)
            let tExp = Date(timeIntervalSinceNow: 3600)
            try await mA.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 888, originalID: 888,
                purchaseDate: tBuy, signedDate: tBuy, expirationDate: tExp, ownershipType: .purchased
            ))) {}
            try await mA.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 888, originalID: 888,
                purchaseDate: tBuy, signedDate: Date(timeIntervalSinceNow: -100), expirationDate: tExp, revocationDate: Date(timeIntervalSinceNow: -100), ownershipType: .purchased
            ))) {}
            XCTAssertEqual(mA.subscriptionGroupStatus, .revoked)
            try await mB.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 889, originalID: 889,
                purchaseDate: Date(timeIntervalSinceNow: -10), signedDate: Date(timeIntervalSinceNow: -10), expirationDate: tExp, ownershipType: .purchased
            ))) {}
            XCTAssertEqual(mA.proAccessState(), .offlineProtected, "另一实例交付全新有效复购 889 后，旧实例 A 不得继续卡死在 .revoked（R11-P1-3A）")

            // (B)
            let (sB, dB) = makeIsolatedSuite()
            defer { dB.removePersistentDomain(forName: sB) }
            let cfgB = StoreKitConfiguration(namespace: sB, maxOfflineGracePeriod: 3600, storeKitInitDelay: 3600)
            let m = StoreKitManager(catalog: .stub, config: cfgB, purchaseCache: PurchaseCache(userDefaults: dB, config: cfgB))
            let tS1 = Date(timeIntervalSinceNow: -150)
            let tS2 = Date(timeIntervalSinceNow: -10)
            try await m.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 895, originalID: 895,
                purchaseDate: tBuy, signedDate: tS1, expirationDate: tExp, revocationDate: tS1, ownershipType: .purchased
            ))) {}
            let s2Tx = EntitlementTransaction(
                productID: "stub.month", productType: .autoRenewable, id: 895, originalID: 895,
                purchaseDate: tBuy, signedDate: tS2, expirationDate: tExp, ownershipType: .purchased
            )
            try await m.refreshEntitlements(from: AsyncStream { c in c.yield(.success(s2Tx)); c.finish() })
            try await m.refreshEntitlements(from: AsyncStream { $0.finish() })
            // 迟到旧组状态再次返回 S1 退款，绝不得重新写入墓碑
            m.applyVerifiedSubscriptionStatusSnapshots([
                .init(
                    productID: "stub.month", id: 895, originalID: 895, ownershipType: .purchased,
                    purchaseDate: tBuy, expirationDate: tExp, signedDate: tS1,
                    revocationDate: tS1, renewalState: .revoked, renewalInfoVerified: false,
                    willAutoRenew: nil, gracePeriodExpirationDate: nil
                )
            ])
            try await m.refreshEntitlements(from: AsyncStream { c in c.yield(.success(s2Tx)); c.finish() })
            let rebuilt = StoreKitManager(catalog: .stub, config: cfgB, purchaseCache: PurchaseCache(userDefaults: dB, config: cfgB))
            XCTAssertEqual(rebuilt.proAccessState(), .offlineProtected, "已合法解除的旧组状态退款 S1 绝不得重新写入墓碑导致冷启动误拒（R11-P1-3B）")
        }

        // R11-P1-4A & P1-4B: (A) 既有过期验证时间 T0 + 部分扫描 + 直接交付 1606；(B) 旧月订阅即将过期时新购年订阅保留独立离线宽限
        do {
            let (sA, dA) = makeIsolatedSuite()
            defer { dA.removePersistentDomain(forName: sA) }
            let cfgA = StoreKitConfiguration(namespace: sA, maxOfflineGracePeriod: 60, storeKitInitDelay: 3600)
            let cacheA = PurchaseCache(userDefaults: dA, config: cfgA)
            let mA = StoreKitManager(catalog: .stub, config: cfgA, purchaseCache: cacheA)
            try await mA.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 1605, originalID: 1605,
                purchaseDate: Date(timeIntervalSinceNow: -200), expirationDate: Date(timeIntervalSinceNow: 3600), ownershipType: .purchased
            ))) {}
            cacheA.setLastValidationTime(Date(timeIntervalSinceNow: -120)) // T0 expired
            let tx1606 = EntitlementTransaction(
                productID: "stub.year", productType: .autoRenewable, id: 1606, originalID: 1606,
                purchaseDate: Date(timeIntervalSinceNow: -10), signedDate: Date(timeIntervalSinceNow: -10),
                expirationDate: Date(timeIntervalSinceNow: 86400), ownershipType: .purchased
            )
            do {
                try await mA.refreshEntitlements(from: AsyncStream { c in
                    c.yield(.success(tx1606))
                    c.yield(.failure(StoreError.failedVerification))
                    c.finish()
                })
            } catch StoreError.failedVerification {}
            try await mA.deliverTransaction(.success(tx1606)) {}
            let rebuiltA = StoreKitManager(catalog: .stub, config: cfgA, purchaseCache: PurchaseCache(userDefaults: dA, config: cfgA))
            XCTAssertEqual(rebuiltA.proAccessState(), .offlineProtected, "过期 T0 后直接交付新订阅 1606 必须为 1606 建立有效离线保护（R11-P1-4A）")

            // (B) 旧离线月订阅仅剩 ~0.15s，交付新年订阅并保留；等待 0.25s 后重建，年订阅仍须获得离线保护且旧月订阅被淘汰
            let (sB, dB) = makeIsolatedSuite()
            defer { dB.removePersistentDomain(forName: sB) }
            let cfgB = StoreKitConfiguration(namespace: sB, maxOfflineGracePeriod: 1.0, storeKitInitDelay: 3600)
            let cacheB = PurchaseCache(userDefaults: dB, config: cfgB)
            cacheB.setLastValidPurchases(["stub.month"])
            cacheB.setLastValidationTime(Date(timeIntervalSinceNow: -0.85))
            let mB = StoreKitManager(catalog: .stub, config: cfgB, purchaseCache: cacheB)
            try await mB.deliverTransaction(.success(.init(
                productID: "stub.year", productType: .autoRenewable, id: 1607, originalID: 1607,
                purchaseDate: Date(), signedDate: Date(), expirationDate: Date(timeIntervalSinceNow: 86400), ownershipType: .purchased
            ))) {}
            try await Task.sleep(nanoseconds: 250_000_000)
            let rebuiltB = StoreKitManager(catalog: .stub, config: cfgB, purchaseCache: PurchaseCache(userDefaults: dB, config: cfgB))
            XCTAssertEqual(rebuiltB.proAccessState(), .offlineProtected, "旧离线月订阅过期后，刚刚直接交付的年订阅必须仍具离线保护（R11-P1-4B）")
            XCTAssertEqual(rebuiltB.purchasedProductIDs, ["stub.year"])
        }

        // R11-P1-5: 持久化相等与排序统一 10µs 精度：X -> X+500µs 正更新必须落盘，随后 X+250µs 迟到退款必须被拒绝
        do {
            let (suite, defaults) = makeIsolatedSuite()
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, maxOfflineGracePeriod: 3600, storeKitInitDelay: 3600)
            let m = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            let tBuy = Date(timeIntervalSinceNow: -200)
            let tExp = Date(timeIntervalSinceNow: 3600)
            let tX = Date(timeIntervalSinceNow: -10)
            let tXPlus500us = tX.addingTimeInterval(0.0005)
            let tXPlus250us = tX.addingTimeInterval(0.00025)
            try await m.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 1505, originalID: 1505,
                purchaseDate: tBuy, signedDate: tX, expirationDate: tExp, ownershipType: .purchased
            ))) {}
            try await m.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 1505, originalID: 1505,
                purchaseDate: tBuy, signedDate: tXPlus500us, expirationDate: tExp, ownershipType: .purchased
            ))) {}
            // 迟到退款 signedDate = X + 250µs < X + 500µs，必须被拒绝
            try await m.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 1505, originalID: 1505,
                purchaseDate: tBuy, signedDate: tXPlus250us, expirationDate: tExp, revocationDate: tXPlus250us, ownershipType: .purchased
            ))) {}
            XCTAssertTrue(m.proAccessState().grantsAccess, "X+500µs 签名更新落盘后，X+250µs 迟到退款必须被拒绝（R11-P1-5）")
        }

        // R11-P1-6: 同交易旧续订意图（.subscribed R1 < R2, willAutoRenew=false）不得覆盖更新的 R2 (willAutoRenew=true)
        do {
            let (suite, defaults) = makeIsolatedSuite()
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, maxOfflineGracePeriod: 3600, storeKitInitDelay: 3600)
            let m = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            let tBuy = Date(timeIntervalSinceNow: -200)
            let tExp = Date(timeIntervalSinceNow: 3600)
            let tR1 = Date(timeIntervalSinceNow: -50)
            let tR2 = Date(timeIntervalSinceNow: -10)
            try await m.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 1616, originalID: 1616,
                purchaseDate: tBuy, signedDate: tBuy, expirationDate: tExp, ownershipType: .purchased
            ))) {}
            m.applyVerifiedSubscriptionStatusSnapshots([
                .init(
                    productID: "stub.month", id: 1616, originalID: 1616, ownershipType: .purchased,
                    purchaseDate: tBuy, expirationDate: tExp, signedDate: tBuy,
                    revocationDate: nil, renewalState: .subscribed, renewalInfoVerified: true,
                    renewalInfoSignedDate: tR2, willAutoRenew: true, gracePeriodExpirationDate: nil
                )
            ])
            XCTAssertEqual(m.userStatus, .activeSubscriber)
            m.applyVerifiedSubscriptionStatusSnapshots([
                .init(
                    productID: "stub.month", id: 1616, originalID: 1616, ownershipType: .purchased,
                    purchaseDate: tBuy, expirationDate: tExp, signedDate: tBuy,
                    revocationDate: nil, renewalState: .subscribed, renewalInfoVerified: true,
                    renewalInfoSignedDate: tR1, willAutoRenew: false, gracePeriodExpirationDate: nil
                )
            ])
            XCTAssertEqual(m.userStatus, .activeSubscriber, "同交易更旧续订签名 R1 < R2 的 willAutoRenew=false 绝不得覆盖更新的 R2（R11-P1-6）")
        }

        // R11-P1-7: 跨实例重置清理 knownGraceDeadlines、阻断旧 Win-Back 购买、且 restorePurchases sync 取消不写登录冷却
        do {
            let (suite, defaults) = makeIsolatedSuite()
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, maxOfflineGracePeriod: 3600, storeKitInitDelay: 3600)
            let syncGate = DeterministicAsyncGate()
            final class GatedCancellingSyncService: StoreKitServiceProtocol, @unchecked Sendable {
                let gate: DeterministicAsyncGate
                init(gate: DeterministicAsyncGate) { self.gate = gate }
                func fetchProducts(for _: Set<String>) async throws -> [Product] { [] }
                func purchase(_: Product, options _: Set<Product.PurchaseOption>) async throws -> Product.PurchaseResult { throw StoreError.unknown }
                func currentEntitlements() -> CurrentEntitlementsStream { AsyncStream { $0.finish() } }
                func transactionUpdates() -> TransactionUpdatesStream { AsyncStream { $0.finish() } }
                func sync() async throws {
                    await gate.enterAndWait()
                    throw StoreKitError.userCancelled
                }
                func checkVerified<T>(_ result: VerificationResult<T>) throws -> T {
                    switch result { case .verified(let v): return v; case .unverified: throw StoreError.failedVerification }
                }
            }
            let svc = GatedCancellingSyncService(gate: syncGate)
            let cache = PurchaseCache(userDefaults: defaults, config: config)
            let mA = StoreKitManager(catalog: .stub, config: config, purchaseCache: cache, storeKitService: svc)
            let mB = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))

            // 1) A 建立宽限 D1，B 重置后 A 交付无关买断，旧宽限 D1 不得写回新账本
            let tBuy = Date(timeIntervalSinceNow: -600)
            let tExp = Date(timeIntervalSinceNow: -60)
            try await mA.refreshEntitlements(from: AsyncStream { c in
                c.yield(.success(.init(
                    productID: "stub.month", productType: .autoRenewable, id: 1711, originalID: 1711,
                    purchaseDate: tBuy, signedDate: tBuy, expirationDate: tExp, ownershipType: .purchased
                )))
                c.finish()
            })
            mA.applyVerifiedSubscriptionStatusSnapshots([
                .init(
                    productID: "stub.month", id: 1711, originalID: 1711, ownershipType: .purchased,
                    purchaseDate: tBuy, expirationDate: tExp, signedDate: tBuy,
                    revocationDate: nil, renewalState: .inGracePeriod, renewalInfoVerified: true,
                    renewalInfoSignedDate: Date(), willAutoRenew: true, gracePeriodExpirationDate: Date(timeIntervalSinceNow: 1800)
                )
            ])
            mB.clearOfflineCache()
            try await mA.deliverTransaction(.success(.init(
                productID: "stub.lifetime", productType: .nonConsumable, id: 1712, originalID: 1712,
                purchaseDate: Date(), ownershipType: .purchased
            ))) {}
            let ledgerAfter = try XCTUnwrap(cache.getEntitlementLedger())
            XCTAssertNil(ledgerAfter.knownGraceDeadlines[1711], "跨实例重置后旧宽限证据 D1 绝不得被 A 写回新账本（R11-P1-7）")

            // 2) restorePurchases() 挂起在 sync() 时 B 重置，随后 sync 抛 userCancelled：必须转为 CancellationError 且不写登录冷却
            let restoreTask = Task { () -> Bool in
                do {
                    try await mA.restorePurchases()
                    return false
                } catch is CancellationError {
                    return true
                } catch {
                    return false
                }
            }
            await syncGate.waitEntered()
            mB.clearOfflineCache()
            await syncGate.release()
            let cancelled = await restoreTask.value
            XCTAssertTrue(cancelled, "restorePurchases 期间跨实例重置必须抛 CancellationError（R11-P1-7）")
            XCTAssertNil(cache.getLastLoginRejectionTime(), "restorePurchases 期间跨实例重置绝不得重新写入登录冷却（R11-P1-7）")
        }

        // R11-P1-8: 商品加载排队取消：启动加载挂起时，取消并发购买任务必须立即抛 CancellationError 而无需等待启动加载完成
        do {
            let (suite, defaults) = makeIsolatedSuite()
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, storeKitInitDelay: 0)
            let service = SlowFirstFetchService()
            let m = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config), storeKitService: service)
            await service.waitFirstFetchStarted()

            let buyTask = Task { () -> Bool in
                do {
                    try await m.purchaseSubscription(.monthly)
                    return false
                } catch is CancellationError {
                    return true
                } catch {
                    return false
                }
            }
            await assertWaitUntil(timeoutSeconds: 2.0, "购买任务必须合并加入在途商品加载（R11-P1-8）") {
                m.activeProductsLoadWaiterCountForTesting >= 2
            }
            buyTask.cancel()
            let buyCancelled = LockedBool()
            let waitBuy = Task {
                if await buyTask.value { buyCancelled.set(true) }
            }
            await awaitTaskWithTimeout(waitBuy, timeoutSeconds: 2.0, message: "取消共享商品加载的排队购买请求绝不得阻塞等待前序启动加载（R11-P1-8）") {
                await service.releaseFirstFetch()
            }
            XCTAssertTrue(buyCancelled.get())
            await service.releaseFirstFetch()
        }

        // R11-P1-9: 退款持久化失败后恢复重试必须发出 1 次 .purchaseRefunded，且再次重复退款不得重发通知或推进版本
        do {
            let (suite, _) = makeIsolatedSuite()
            let defaults = SelectiveDropDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, maxOfflineGracePeriod: 3600, storeKitInitDelay: 3600)
            let m = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            let refundCount = LockedInt()
            let token = NotificationCenter.default.addObserver(forName: .purchaseRefunded, object: m, queue: nil) { _ in
                refundCount.inc()
            }
            defer { NotificationCenter.default.removeObserver(token) }

            let tBuy = Date(timeIntervalSinceNow: -100)
            let tExp = Date(timeIntervalSinceNow: 3600)
            try await m.deliverTransaction(.success(.init(
                productID: "stub.month", productType: .autoRenewable, id: 55, originalID: 55,
                purchaseDate: tBuy, signedDate: tBuy, expirationDate: tExp, ownershipType: .purchased
            ))) {}
            let refund55 = EntitlementTransaction(
                productID: "stub.month", productType: .autoRenewable, id: 55, originalID: 55,
                purchaseDate: tBuy, signedDate: Date(), expirationDate: tExp, revocationDate: Date(), ownershipType: .purchased
            )
            defaults.blockedKeys = [config.chainNegativeWatermarksKey]
            do { try await m.deliverTransaction(.success(refund55)) {}; XCTFail("Expected fail") } catch {}
            XCTAssertEqual(refundCount.get(), 0)

            defaults.blockedKeys = []
            try await m.deliverTransaction(.success(refund55)) {}
            XCTAssertEqual(refundCount.get(), 1, "退款持久化失败后恢复重试必须准确发出 1 次 .purchaseRefunded 通知（R11-P1-9）")

            let cache = PurchaseCache(userDefaults: defaults, config: config)
            let nsAfterSuccess = cache.getRawNamespaceVersion()
            try await m.deliverTransaction(.success(refund55)) {}
            XCTAssertEqual(refundCount.get(), 1, "完全重复退款绝不得再次触发通知")
            XCTAssertEqual(cache.getRawNamespaceVersion(), nsAfterSuccess, "完全重复退款绝不得无谓推进 namespaceVersion（R11-P1-9）")
        }

        // R11-P1-10 & R11-P2-5: 显式介绍性优惠核对周期与价格；折扣按精确月/年比例换算；购买用户取消映射为 StoreError.userCancelled 且不写冷却
        do {
            // (1) R11-P1-10
            XCTAssertFalse(StoreKitManager.introductoryOfferMatches(
                requested: .freeTrial(period: .init(value: 1, unit: .month)),
                storeMode: .freeTrial,
                storePeriod: .init(value: 1, unit: .week),
                storeDisplayPrice: "$0.00"
            ), "月订阅 1 周试用绝不得匹配显式请求的 1 个月试用（R11-P1-10）")
            XCTAssertTrue(StoreKitManager.introductoryOfferMatches(
                requested: .freeTrial(period: .init(value: 1, unit: .week)),
                storeMode: .freeTrial,
                storePeriod: .init(value: 1, unit: .week),
                storeDisplayPrice: "$0.00"
            ))
            XCTAssertFalse(StoreKitManager.introductoryOfferMatches(
                requested: .payAsYouGo(firstPrice: "$0.99", period: .init(value: 1, unit: .month)),
                storeMode: .payAsYouGo,
                storePeriod: .init(value: 1, unit: .month),
                storeDisplayPrice: "$1.99"
            ))
            XCTAssertFalse(StoreKitManager.introductoryOfferMatches(
                requested: .payUpFront(discountedPrice: "$9.99", period: .init(value: 6, unit: .month)),
                storeMode: .payUpFront,
                storePeriod: .init(value: 3, unit: .month),
                storeDisplayPrice: "$9.99"
            ))

            // (2) R11-P2-5 折扣精确换算：年付 120 vs 半年预付 30 -> 精确 50%
            let discount = OfferStrategy.computeDiscountPercentage(
                originalPrice: 120,
                basePeriod: .init(value: 1, unit: .year),
                offerPrice: 30,
                offerPeriod: .init(value: 6, unit: .month),
                periodCount: 1,
                paymentMode: .payUpFront
            )
            XCTAssertEqual(discount, 50, "年付 120 对比 6 个月预付 30 必须精确得出 50% 折扣（R11-P2-5）")

            // (3) R11-P2-5 购买路径 fetchProducts 抛 StoreKitError.userCancelled -> 映射为 StoreError.userCancelled 且不写登录冷却
            final class CancellingFetchService: StoreKitServiceProtocol, @unchecked Sendable {
                func fetchProducts(for _: Set<String>) async throws -> [Product] { throw StoreKitError.userCancelled }
                func purchase(_: Product, options _: Set<Product.PurchaseOption>) async throws -> Product.PurchaseResult { throw StoreKitError.userCancelled }
                func currentEntitlements() -> CurrentEntitlementsStream { AsyncStream { $0.finish() } }
                func transactionUpdates() -> TransactionUpdatesStream { AsyncStream { $0.finish() } }
                func sync() async throws {}
                func checkVerified<T>(_ result: VerificationResult<T>) throws -> T {
                    switch result { case .verified(let v): return v; case .unverified: throw StoreError.failedVerification }
                }
            }
            let (suite, defaults) = makeIsolatedSuite()
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, storeKitInitDelay: 3600)
            let cache = PurchaseCache(userDefaults: defaults, config: config)
            let m = StoreKitManager(catalog: .stub, config: config, purchaseCache: cache, storeKitService: CancellingFetchService())
            do {
                try await m.purchaseSubscription(.monthly)
                XCTFail("Expected StoreError.userCancelled")
            } catch StoreError.userCancelled {
                // expected
            } catch {
                XCTFail("Expected StoreError.userCancelled, got \(error)")
            }
            XCTAssertNil(cache.getLastLoginRejectionTime(), "显式购买用户取消映射为 StoreError.userCancelled 时不得写入登录冷却（R11-P2-5）")
        }
    }
}

private final class LockedStringBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: String?
    func set(_ newValue: String) { lock.withLock { value = newValue } }
    func get() -> String? { lock.withLock { value } }
}

private func awaitTaskWithTimeout<Success: Sendable>(
    _ task: Task<Success, Never>,
    timeoutSeconds: TimeInterval = 2.0,
    message: String = "Timed out waiting for task completion",
    onTimeout: @escaping @Sendable () async -> Void = {},
    file: StaticString = #filePath,
    line: UInt = #line
) async {
    let completed = LockedBool()
    let waiter = Task {
        _ = await task.value
        completed.set(true)
    }
    let deadline = ContinuousClock.now + .milliseconds(Int(max(50, timeoutSeconds * 1000)))
    while !completed.get() && ContinuousClock.now < deadline {
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
    if !completed.get() {
        XCTFail("\(message) (timeout=\(timeoutSeconds)s)", file: file, line: line)
        task.cancel()
        await onTimeout()
        let drainDeadline = ContinuousClock.now + .milliseconds(500)
        while !completed.get() && ContinuousClock.now < drainDeadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        waiter.cancel()
    }
}

private final class LockedTaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<Void, Never>?
    private var cancelRequested = false

    func set(_ newTask: Task<Void, Never>) {
        let shouldCancel = lock.withLock { () -> Bool in
            task = newTask
            return cancelRequested
        }
        if shouldCancel { newTask.cancel() }
    }

    func cancel() {
        let target = lock.withLock { () -> Task<Void, Never>? in
            cancelRequested = true
            return task
        }
        target?.cancel()
    }
}

private actor DeterministicAsyncGate {
    private var entered = false
    private var released = false
    private var enterWaiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func enterAndWait() async {
        entered = true
        for w in enterWaiters.values { w.resume(returning: true) }
        enterWaiters.removeAll()
        if released { return }
        await withCheckedContinuation { cont in
            releaseWaiters.append(cont)
        }
    }

    private func registerEnterWaiter(id: UUID, cont: CheckedContinuation<Bool, Never>) {
        if entered {
            cont.resume(returning: true)
        } else {
            enterWaiters[id] = cont
        }
    }

    private func timeoutEnterWaiter(id: UUID) {
        if let cont = enterWaiters.removeValue(forKey: id) {
            cont.resume(returning: false)
        }
    }

    func waitEntered(timeoutSeconds: TimeInterval = 2.0, file: StaticString = #filePath, line: UInt = #line) async {
        if entered { return }
        let id = UUID()
        let ok = await withCheckedContinuation { cont in
            self.registerEnterWaiter(id: id, cont: cont)
            Task {
                try? await Task.sleep(nanoseconds: UInt64(max(0.05, timeoutSeconds) * 1_000_000_000))
                self.timeoutEnterWaiter(id: id)
            }
        }
        if !ok {
            XCTFail("DeterministicAsyncGate.waitEntered timed out after \(timeoutSeconds)s", file: file, line: line)
            release()
        }
    }

    func release() {
        released = true
        for w in releaseWaiters { w.resume() }
        releaseWaiters.removeAll()
    }
}

private actor StreamConsumptionBarrier {
    private var consumed = false
    private var consumedWaiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
    private var released = false
    private var finishWaiters: [CheckedContinuation<Void, Never>] = []

    func markConsumedAndWaitForRelease() async {
        consumed = true
        for cont in consumedWaiters.values { cont.resume(returning: true) }
        consumedWaiters.removeAll()
        if released { return }
        await withCheckedContinuation { finishWaiters.append($0) }
    }

    private func registerConsumedWaiter(id: UUID, cont: CheckedContinuation<Bool, Never>) {
        if consumed {
            cont.resume(returning: true)
        } else {
            consumedWaiters[id] = cont
        }
    }

    private func timeoutConsumedWaiter(id: UUID) {
        if let cont = consumedWaiters.removeValue(forKey: id) {
            cont.resume(returning: false)
        }
    }

    func waitConsumed(timeoutSeconds: TimeInterval = 2.0, file: StaticString = #filePath, line: UInt = #line) async {
        if consumed { return }
        let id = UUID()
        let ok = await withCheckedContinuation { cont in
            self.registerConsumedWaiter(id: id, cont: cont)
            Task {
                try? await Task.sleep(nanoseconds: UInt64(max(0.05, timeoutSeconds) * 1_000_000_000))
                self.timeoutConsumedWaiter(id: id)
            }
        }
        if !ok {
            XCTFail("StreamConsumptionBarrier.waitConsumed timed out after \(timeoutSeconds)s", file: file, line: line)
            releaseFinish()
        }
    }

    func releaseFinish() {
        released = true
        for cont in finishWaiters { cont.resume() }
        finishWaiters.removeAll()
    }
}

private struct GatedSingleItemStream: AsyncSequence, Sendable {
    typealias Element = Result<EntitlementTransaction, Error>
    let item: Element
    let barrier: StreamConsumptionBarrier

    struct AsyncIterator: AsyncIteratorProtocol {
        var emitted = false
        let item: Element
        let barrier: StreamConsumptionBarrier

        mutating func next() async throws -> Element? {
            if !emitted {
                emitted = true
                return item
            }
            await barrier.markConsumedAndWaitForRelease()
            return nil
        }
    }

    func makeAsyncIterator() -> AsyncIterator {
        AsyncIterator(item: item, barrier: barrier)
    }
}

@available(iOS 17.0, macOS 14.0, watchOS 10.0, tvOS 17.0, *)
private struct ValueTypeCustomPurchaseCache: PurchaseCacheProtocol {
    func getLastValidPurchases() -> Set<String> { [] }
    func setLastValidPurchases(_: Set<String>) {}
    func getLastValidationTime() -> Date? { nil }
    func setLastValidationTime(_: Date?) {}
    func getCachedUserStatus() -> UserSubscriptionStatus? { nil }
    func setCachedUserStatus(_: UserSubscriptionStatus) {}
    func getLastLoginRejectionTime() -> Date? { nil }
    func setLastLoginRejectionTime(_: Date?) {}
    func getLastForegroundCheckTime() -> Date? { nil }
    func setLastForegroundCheckTime(_: Date?) {}
    func clearAllCache() {}
    func getOfflineProtectionStatus(maxGracePeriod _: TimeInterval) -> (isProtected: Bool, remainingTime: TimeInterval?) { (false, nil) }
    func shouldValidateOnStartup() -> Bool { false }
    func shouldCheckOnForeground() -> Bool { false }
    func isInLoginCooldown() -> Bool { false }
    func inferUserStatusFromPurchases() -> UserSubscriptionStatus { .newUser }
}

@available(iOS 17.0, macOS 14.0, watchOS 10.0, tvOS 17.0, *)
private final class MinimalCustomPurchaseCache: PurchaseCacheProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var purchases: Set<String> = []
    private var validationTime: Date?
    private var status: UserSubscriptionStatus?
    private var loginRejection: Date?
    private var foregroundCheck: Date?
    private var history: Set<String> = []
    private var lifetime = false

    func getLastValidPurchases() -> Set<String> { lock.withLock { purchases } }
    func setLastValidPurchases(_ purchases: Set<String>) { lock.withLock { self.purchases = purchases } }
    func getLastValidationTime() -> Date? { lock.withLock { validationTime } }
    func setLastValidationTime(_ date: Date?) { lock.withLock { validationTime = date } }
    func getCachedUserStatus() -> UserSubscriptionStatus? { lock.withLock { status } }
    func setCachedUserStatus(_ status: UserSubscriptionStatus) { lock.withLock { self.status = status } }
    func getLastLoginRejectionTime() -> Date? { lock.withLock { loginRejection } }
    func setLastLoginRejectionTime(_ date: Date?) { lock.withLock { loginRejection = date } }
    func getLastForegroundCheckTime() -> Date? { lock.withLock { foregroundCheck } }
    func setLastForegroundCheckTime(_ date: Date?) { lock.withLock { foregroundCheck = date } }
    func clearAllCache() {
        lock.withLock {
            purchases = []; validationTime = nil; status = nil; loginRejection = nil; foregroundCheck = nil; history = []; lifetime = false
        }
    }
    func getOfflineProtectionStatus(maxGracePeriod _: TimeInterval) -> (isProtected: Bool, remainingTime: TimeInterval?) { (false, nil) }
    func shouldValidateOnStartup() -> Bool { false }
    func shouldCheckOnForeground() -> Bool { false }
    func isInLoginCooldown() -> Bool { false }
    func inferUserStatusFromPurchases() -> UserSubscriptionStatus { lock.withLock { purchases.isEmpty ? .newUser : .activeSubscriber } }
    func getSubscriptionHistory() -> Set<String> { lock.withLock { history } }
    func recordSubscriptionHistory(_ productIDs: Set<String>) { lock.withLock { history.formUnion(productIDs) } }
    func clearSubscriptionHistory() { lock.withLock { history.removeAll() } }
    func hasLifetimeEntitlement() -> Bool { lock.withLock { lifetime } }
    func setLifetimeEntitlement(_ entitlement: Bool) { lock.withLock { lifetime = entitlement } }
}

@available(iOS 17.0, macOS 14.0, watchOS 10.0, tvOS 17.0, *)
private final class MirrorTrapSigner: PromotionalOfferSigning, CustomReflectable, @unchecked Sendable {
    private let lock = NSLock()
    private var _mirrorInvoked = false
    var mirrorInvoked: Bool { lock.withLock { _mirrorInvoked } }

    var customMirror: Mirror {
        lock.withLock { _mirrorInvoked = true }
        return Mirror(self, children: [])
    }

    func signingInfo(for _: Product, offer: Product.SubscriptionOffer) async throws -> PromotionalOfferSignature {
        PromotionalOfferSignature(
            offerID: offer.id ?? "offer",
            keyIdentifier: "key",
            nonce: UUID(),
            signature: Data([1]),
            timestamp: Int(Date().timeIntervalSince1970 * 1000)
        )
    }
}

@available(iOS 17.0, macOS 14.0, watchOS 10.0, tvOS 17.0, *)
private final class PurchaseCountingService: StoreKitServiceProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var _fetchCallCount = 0
    private var _purchaseCallCount = 0
    var fetchCallCount: Int { lock.withLock { _fetchCallCount } }
    var purchaseCallCount: Int { lock.withLock { _purchaseCallCount } }

    func fetchProducts(for _: Set<String>) async throws -> [Product] {
        lock.withLock { _fetchCallCount += 1 }
        return []
    }
    func purchase(_: Product, options _: Set<Product.PurchaseOption>) async throws -> Product.PurchaseResult {
        lock.withLock { _purchaseCallCount += 1 }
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

@available(iOS 17.0, macOS 14.0, watchOS 10.0, tvOS 17.0, *)
private final class ConcurrencyTrackingSigner: PromotionalOfferSigning, @unchecked Sendable {
    private let lock = NSLock()
    private var inFlight = 0
    private var _maxConcurrentCalls = 0
    private var _totalCalls = 0
    var maxConcurrentCalls: Int { lock.withLock { _maxConcurrentCalls } }
    var totalCalls: Int { lock.withLock { _totalCalls } }

    func simulateWork() async throws {
        lock.withLock {
            inFlight += 1
            _totalCalls += 1
            if inFlight > _maxConcurrentCalls { _maxConcurrentCalls = inFlight }
        }
        try await Task.sleep(nanoseconds: 15_000_000)
        lock.withLock {
            inFlight -= 1
        }
    }

    func signingInfo(for _: Product, offer: Product.SubscriptionOffer) async throws -> PromotionalOfferSignature {
        try await simulateWork()
        return PromotionalOfferSignature(
            offerID: offer.id ?? "offer",
            keyIdentifier: "key",
            nonce: UUID(),
            signature: Data([1, 2, 3]),
            timestamp: Int(Date().timeIntervalSince1970 * 1000)
        )
    }
}

@available(iOS 17.0, macOS 14.0, watchOS 10.0, tvOS 17.0, *)
private actor CancellableFetchGate {
    var started = false
    var cancelled = false
    var startWaiter: CheckedContinuation<Void, Never>?

    func markStarted() {
        started = true
        startWaiter?.resume()
        startWaiter = nil
    }

    func markCancelled() {
        cancelled = true
    }

    func waitStarted() async {
        if started { return }
        await withCheckedContinuation { cont in startWaiter = cont }
    }

    func isCancelled() -> Bool { cancelled }
}

@available(iOS 17.0, macOS 14.0, watchOS 10.0, tvOS 17.0, *)
private final class CancellableFetchService: StoreKitServiceProtocol, @unchecked Sendable {
    private let gate = CancellableFetchGate()

    func fetchProducts(for _: Set<String>) async throws -> [Product] {
        await gate.markStarted()
        do {
            try await Task.sleep(nanoseconds: 5_000_000_000)
            return []
        } catch is CancellationError {
            await gate.markCancelled()
            throw CancellationError()
        }
    }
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
    func waitFetchStarted() async { await gate.waitStarted() }
    func waitFetchCancelled(timeoutSeconds: Double) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if await gate.isCancelled() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return await gate.isCancelled()
    }
}

private final class LockedInt: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func inc() { lock.withLock { value += 1 } }
    func incAndGet() -> Int { lock.withLock { value += 1; return value } }
    func dec() { lock.withLock { value -= 1 } }
    func setMax(_ candidate: Int) { lock.withLock { if candidate > value { value = candidate } } }
    func get() -> Int { lock.withLock { value } }
}

@available(iOS 17.0, macOS 14.0, watchOS 10.0, tvOS 17.0, *)
private actor SecondInstantGate {
    var count = 0
    var firstContinuation: AsyncStream<VerificationResult<Transaction>>.Continuation?
    var firstWaiters: [UUID: CheckedContinuation<Bool, Never>] = [:]

    func nextStream(_ continuation: AsyncStream<VerificationResult<Transaction>>.Continuation) {
        count += 1
        if count == 1 {
            firstContinuation = continuation
            for w in firstWaiters.values { w.resume(returning: true) }
            firstWaiters.removeAll()
        } else {
            continuation.finish()
        }
    }

    private func registerFirstWaiter(id: UUID, cont: CheckedContinuation<Bool, Never>) {
        if count >= 1 {
            cont.resume(returning: true)
        } else {
            firstWaiters[id] = cont
        }
    }

    private func timeoutFirstWaiter(id: UUID) {
        if let cont = firstWaiters.removeValue(forKey: id) {
            cont.resume(returning: false)
        }
    }

    func waitFirst(timeoutSeconds: TimeInterval = 2.0, file: StaticString = #filePath, line: UInt = #line) async {
        if count >= 1 { return }
        let id = UUID()
        let ok = await withCheckedContinuation { cont in
            self.registerFirstWaiter(id: id, cont: cont)
            Task {
                try? await Task.sleep(nanoseconds: UInt64(max(0.05, timeoutSeconds) * 1_000_000_000))
                self.timeoutFirstWaiter(id: id)
            }
        }
        if !ok {
            XCTFail("SecondInstantGate.waitFirst timed out after \(timeoutSeconds)s", file: file, line: line)
            firstContinuation?.finish()
        }
    }

    func total() -> Int { count }
}

@available(iOS 17.0, macOS 14.0, watchOS 10.0, tvOS 17.0, *)
private final class SecondInstantRestoreService: StoreKitServiceProtocol, @unchecked Sendable {
    private let gate = SecondInstantGate()
    func fetchProducts(for _: Set<String>) async throws -> [Product] { [] }
    func purchase(_: Product, options _: Set<Product.PurchaseOption>) async throws -> Product.PurchaseResult { throw StoreError.unknown }
    func currentEntitlements() -> CurrentEntitlementsStream {
        AsyncStream { c in Task { await self.gate.nextStream(c) } }
    }
    func transactionUpdates() -> TransactionUpdatesStream { AsyncStream { $0.finish() } }
    func sync() async throws {}
    func checkVerified<T>(_ result: VerificationResult<T>) throws -> T {
        switch result {
        case .verified(let value): return value
        case .unverified: throw StoreError.failedVerification
        }
    }
    func waitFirstStarted() async { await gate.waitFirst() }
    func totalStreams() async -> Int { await gate.total() }
}

// MARK: - Thread-Safe Test Doubles

private final class LockedBool: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set(_ newValue: Bool) { lock.withLock { value = newValue } }
    func get() -> Bool { lock.withLock { value } }
}

private final class SelectiveDropDefaults: UserDefaults, @unchecked Sendable {
    private let lock = NSLock()
    private var _blockedKeys: Set<String> = []
    var blockedKeys: Set<String> {
        get { lock.withLock { _blockedKeys } }
        set { lock.withLock { _blockedKeys = newValue } }
    }
    override func set(_ value: Any?, forKey key: String) {
        if !blockedKeys.contains(key) {
            super.set(value, forKey: key)
        }
    }
    override func removeObject(forKey key: String) {
        if !blockedKeys.contains(key) {
            super.removeObject(forKey: key)
        }
    }
}

@available(iOS 17.0, macOS 14.0, watchOS 10.0, tvOS 17.0, *)
private actor MultiStreamGate {
    var continuations: [AsyncStream<VerificationResult<Transaction>>.Continuation] = []
    var waiters: [(id: UUID, target: Int, cont: CheckedContinuation<Bool, Never>)] = []
    let maxExpectedStreams: Int?

    init(maxExpectedStreams: Int? = nil) {
        self.maxExpectedStreams = maxExpectedStreams
    }

    func onStart(_ continuation: AsyncStream<VerificationResult<Transaction>>.Continuation) {
        continuations.append(continuation)
        let current = continuations.count
        if let maxExpectedStreams, current > maxExpectedStreams {
            XCTFail("Unexpected stream #\(current) started (maxExpectedStreams=\(maxExpectedStreams))")
            continuation.finish()
        }
        var remaining: [(id: UUID, target: Int, cont: CheckedContinuation<Bool, Never>)] = []
        for w in waiters {
            if current >= w.target {
                w.cont.resume(returning: true)
            } else {
                remaining.append(w)
            }
        }
        waiters = remaining
    }

    private func registerWaiter(id: UUID, target: Int, cont: CheckedContinuation<Bool, Never>) {
        if continuations.count >= target {
            cont.resume(returning: true)
        } else {
            waiters.append((id: id, target: target, cont: cont))
        }
    }

    private func timeoutWaiter(id: UUID) {
        if let idx = waiters.firstIndex(where: { $0.id == id }) {
            let entry = waiters.remove(at: idx)
            entry.cont.resume(returning: false)
        }
    }

    func waitUntil(count target: Int, timeoutSeconds: TimeInterval = 2.0, file: StaticString = #filePath, line: UInt = #line) async {
        if continuations.count >= target { return }
        let id = UUID()
        let ok = await withCheckedContinuation { cont in
            self.registerWaiter(id: id, target: target, cont: cont)
            Task {
                try? await Task.sleep(nanoseconds: UInt64(max(0.05, timeoutSeconds) * 1_000_000_000))
                self.timeoutWaiter(id: id)
            }
        }
        if !ok {
            XCTFail("MultiStreamGate.waitUntil(\(target)) timed out after \(timeoutSeconds)s (actual=\(continuations.count))", file: file, line: line)
            finishAll()
        }
    }

    func finish(at index: Int) {
        guard index < continuations.count else { return }
        continuations[index].finish()
    }

    func finishAll() {
        for cont in continuations {
            cont.finish()
        }
    }

    func count() -> Int { continuations.count }
}

@available(iOS 17.0, macOS 14.0, watchOS 10.0, tvOS 17.0, *)
private final class ControlledEntitlementsService: StoreKitServiceProtocol, @unchecked Sendable {
    private let gate: MultiStreamGate

    init(maxExpectedStreams: Int? = nil) {
        self.gate = MultiStreamGate(maxExpectedStreams: maxExpectedStreams)
    }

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

    func waitUntilStreamCount(_ target: Int) async { await gate.waitUntil(count: target) }
    func streamCallCount() async -> Int { await gate.count() }
    func finishStream(at index: Int) async { await gate.finish(at: index) }
    func finishAllStreams() async { await gate.finishAll() }
}

@available(iOS 17.0, macOS 14.0, watchOS 10.0, tvOS 17.0, *)
private actor SlowFetchCoordinator {
    var fetchCount = 0
    var firstFetchStartedWaiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
    var firstFetchReleaseWaiters: [CheckedContinuation<Void, Never>] = []
    var firstFetchReleased = false
    var entitlementCalls = 0
    var entitlementWaiter: CheckedContinuation<Void, Never>?

    func onFetch() async {
        fetchCount += 1
        let isFirst = (fetchCount == 1)
        if isFirst {
            for w in firstFetchStartedWaiters.values { w.resume(returning: true) }
            firstFetchStartedWaiters.removeAll()
            if !firstFetchReleased {
                await withCheckedContinuation { cont in
                    firstFetchReleaseWaiters.append(cont)
                }
            }
        }
    }

    private func registerFirstFetchWaiter(id: UUID, cont: CheckedContinuation<Bool, Never>) {
        if fetchCount >= 1 {
            cont.resume(returning: true)
        } else {
            firstFetchStartedWaiters[id] = cont
        }
    }

    private func timeoutFirstFetchWaiter(id: UUID) {
        if let cont = firstFetchStartedWaiters.removeValue(forKey: id) {
            cont.resume(returning: false)
        }
    }

    func waitFirstFetchStarted(timeoutSeconds: TimeInterval = 2.0, file: StaticString = #filePath, line: UInt = #line) async {
        if fetchCount >= 1 { return }
        let id = UUID()
        let ok = await withCheckedContinuation { cont in
            self.registerFirstFetchWaiter(id: id, cont: cont)
            Task {
                try? await Task.sleep(nanoseconds: UInt64(max(0.05, timeoutSeconds) * 1_000_000_000))
                self.timeoutFirstFetchWaiter(id: id)
            }
        }
        if !ok {
            XCTFail("SlowFetchCoordinator.waitFirstFetchStarted timed out after \(timeoutSeconds)s", file: file, line: line)
            releaseFirstFetch()
        }
    }

    func releaseFirstFetch() {
        firstFetchReleased = true
        for w in firstFetchReleaseWaiters { w.resume() }
        firstFetchReleaseWaiters.removeAll()
    }

    func onEntitlements() {
        entitlementCalls += 1
        entitlementWaiter?.resume()
        entitlementWaiter = nil
    }

    func waitEntitlementCheck() async {
        if entitlementCalls > 0 { return }
        await withCheckedContinuation { cont in
            entitlementWaiter = cont
        }
    }

    func hasEntitlementCheck() -> Bool { entitlementCalls > 0 }
}

@available(iOS 17.0, macOS 14.0, watchOS 10.0, tvOS 17.0, *)
private final class SlowFirstFetchService: StoreKitServiceProtocol, @unchecked Sendable {
    private let coord = SlowFetchCoordinator()

    func fetchProducts(for _: Set<String>) async throws -> [Product] {
        await coord.onFetch()
        return []
    }
    func purchase(_: Product, options _: Set<Product.PurchaseOption>) async throws -> Product.PurchaseResult {
        throw StoreError.unknown
    }
    func currentEntitlements() -> CurrentEntitlementsStream {
        AsyncStream { continuation in
            Task {
                await self.coord.onEntitlements()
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

    func waitFirstFetchStarted() async { await coord.waitFirstFetchStarted() }
    func releaseFirstFetch() async { await coord.releaseFirstFetch() }
    func waitEntitlementCheck(timeoutSeconds: Double) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if await coord.hasEntitlementCheck() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return await coord.hasEntitlementCheck()
    }
}

@available(iOS 17.0, macOS 14.0, watchOS 10.0, tvOS 17.0, *)
private final class ThrowingSyncService: StoreKitServiceProtocol, @unchecked Sendable {
    private let error: Error
    init(error: Error) { self.error = error }
    func fetchProducts(for _: Set<String>) async throws -> [Product] { [] }
    func purchase(_: Product, options _: Set<Product.PurchaseOption>) async throws -> Product.PurchaseResult { throw StoreError.unknown }
    func currentEntitlements() -> CurrentEntitlementsStream { AsyncStream { $0.finish() } }
    func transactionUpdates() -> TransactionUpdatesStream { AsyncStream { $0.finish() } }
    func sync() async throws { throw error }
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
