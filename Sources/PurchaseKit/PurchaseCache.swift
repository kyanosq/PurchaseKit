import Foundation

// MARK: - Purchase Cache Service

public protocol PurchaseCacheProtocol {
    func getLastValidPurchases() -> Set<String>
    func setLastValidPurchases(_ purchases: Set<String>)
    func getLastValidationTime() -> Date?
    func setLastValidationTime(_ date: Date?)
    func getCachedUserStatus() -> UserSubscriptionStatus?
    func setCachedUserStatus(_ status: UserSubscriptionStatus)
    func getLastLoginRejectionTime() -> Date?
    func setLastLoginRejectionTime(_ date: Date?)
    func getLastForegroundCheckTime() -> Date?
    func setLastForegroundCheckTime(_ date: Date?)
    func clearAllCache()
    /// 清理可挥发的访问证据，但保留可持久的订阅历史与终身证据。
    /// 仅在离线宽限期过期时使用；完整重置仍用 `clearAllCache()`。
    func clearVolatileCache()
    func getOfflineProtectionStatus(maxGracePeriod: TimeInterval) -> (isProtected: Bool, remainingTime: TimeInterval?)
    func shouldValidateOnStartup() -> Bool
    func shouldCheckOnForeground() -> Bool
    func isInLoginCooldown() -> Bool
    func inferUserStatusFromPurchases() -> UserSubscriptionStatus

    /// 经过验证后写入的订阅历史证据（与当前权益 ID 分离）。仅累加，不在权益过期时抹除。
    func getSubscriptionHistory() -> Set<String>
    func recordSubscriptionHistory(_ productIDs: Set<String>)
    func clearSubscriptionHistory()

    /// 终身买断的非过期权益标记。
    func hasLifetimeEntitlement() -> Bool
    func setLifetimeEntitlement(_ entitlement: Bool)
}

/// 默认实现：测试替身若不关心历史/终身证据，可得到安全的“空”语义。
public extension PurchaseCacheProtocol {
    func getSubscriptionHistory() -> Set<String> { [] }
    func recordSubscriptionHistory(_ productIDs: Set<String>) {}
    func clearSubscriptionHistory() {}
    func hasLifetimeEntitlement() -> Bool { false }
    func setLifetimeEntitlement(_ entitlement: Bool) {}
    /// 默认退回到全量清理：不区分可挥发/可持久的替身仍按旧行为整体清空，
    /// 绝不静默少清。真实 `PurchaseCache` 覆盖该方法以保留历史与终身证据。
    func clearVolatileCache() { clearAllCache() }
}

/// 进程内按命名空间键共享的重置代数注册表：即使重置期间持久化版本键写失败，
/// 同进程存活的同命名空间 manager 也能可靠识别并拒绝重置前启动的旧扫描（R8 P0-4）。
final class NamespaceResetRegistry: @unchecked Sendable {
    static let shared = NamespaceResetRegistry()
    private let lock = NSLock()
    private var generations: [String: UInt64] = [:]

    func generation(for namespace: String) -> UInt64 {
        lock.withLock { generations[namespace] ?? 0 }
    }

    @discardableResult
    func bump(for namespace: String) -> UInt64 {
        lock.withLock {
            let next = (generations[namespace] ?? 0) &+ 1
            generations[namespace] = next
            return next
        }
    }
}

/// 进程内按命名空间键共享的单调时钟注册表：
/// 1) 使用标准库 `ContinuousClock`（避免 `ProcessInfo.systemUptime` 引入额外 Required Reason API）；
/// 2) 同一进程内重建 `PurchaseCache` 实例后，仍共享已观察到的过期记录与单调不增宽限上界。
@available(iOS 16.0, macOS 13.0, watchOS 9.0, tvOS 16.0, *)
internal final class NamespaceMonotonicClockStore: @unchecked Sendable {
    static let shared = NamespaceMonotonicClockStore()

    private static let maxExpiredHistory = 64

    private struct Entry {
        var observedExpiredValidations: Set<TimeInterval> = []
        var observedExpiredOrder: [TimeInterval] = []
        var monotonicGraceCap: [TimeInterval: (remaining: TimeInterval, instant: ContinuousClock.Instant)] = [:]

        mutating func markExpired(_ epoch: TimeInterval) {
            if observedExpiredValidations.insert(epoch).inserted {
                observedExpiredOrder.append(epoch)
                if observedExpiredOrder.count > NamespaceMonotonicClockStore.maxExpiredHistory {
                    let evicted = observedExpiredOrder.removeFirst()
                    observedExpiredValidations.remove(evicted)
                }
            }
            monotonicGraceCap.removeValue(forKey: epoch)
        }
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]

    /// 写入新验证时间后仅重置瞬态宽限上界，保留已观察到的历史过期时间戳否决记录（R5 P2-2）。
    func resetTransientCaps(for key: String) {
        lock.withLock {
            guard var entry = entries[key] else { return }
            entry.monotonicGraceCap.removeAll()
            entries[key] = entry
        }
    }

    /// 仅在 `clearAllCache()` 全量清理时清除全部历史记录（含逐来源离线验证时间上界）。
    func resetAll(for key: String) {
        lock.withLock {
            _ = entries.removeValue(forKey: key)
            let prefix = key + ".src."
            for existingKey in entries.keys where existingKey.hasPrefix(prefix) {
                entries.removeValue(forKey: existingKey)
            }
        }
    }

    func evaluate(
        key: String,
        validationEpoch: TimeInterval,
        wallRemaining: TimeInterval
    ) -> (isProtected: Bool, remainingTime: TimeInterval?) {
        let nowInstant = ContinuousClock.now
        return lock.withLock {
            var entry = entries[key] ?? Entry()
            if entry.observedExpiredValidations.contains(validationEpoch) {
                return (false, nil)
            }
            var effectiveRemaining = wallRemaining
            if let previous = entry.monotonicGraceCap[validationEpoch] {
                let deltaDuration = previous.instant.duration(to: nowInstant)
                let monotonicDelta = max(0, Self.seconds(from: deltaDuration))
                effectiveRemaining = min(effectiveRemaining, previous.remaining - monotonicDelta)
            }
            guard effectiveRemaining > 0 else {
                entry.markExpired(validationEpoch)
                entries[key] = entry
                return (false, nil)
            }
            entry.monotonicGraceCap[validationEpoch] = (effectiveRemaining, nowInstant)
            entries[key] = entry
            return (true, effectiveRemaining)
        }
    }

    private static func seconds(from duration: Duration) -> TimeInterval {
        let comps = duration.components
        return TimeInterval(comps.seconds) + TimeInterval(comps.attoseconds) * 1e-18
    }
}

/// 统一持久化后端协议：`PurchaseCache` 直接落盘至 `UserDefaults`，
/// 自定义 `PurchaseCacheProtocol` 经按稳定命名空间持久化的附属 `PurchaseCache` 获得跨重建、跨值类型、跨进程重启的同等保护（R6 P1-6）。
protocol PurchaseCacheDurabilityBacking: AnyObject {
    var isConcretePurchaseCache: Bool { get }
    var hasExplicitLifetimeDecision: Bool { get }

    func getRawRevokedTransactionIDs() -> Set<UInt64>
    func getRevokedTransactionIDs() -> Set<UInt64>
    func recordRevokedTransactionIDs(_ ids: Set<UInt64>)
    func removeRevokedTransactionIDs(_ ids: Set<UInt64>)

    func getRawRevokedTransactionMeta() -> [UInt64: PurchaseCache.RevokedTransactionMeta]
    func getRevokedTransactionMeta() -> [UInt64: PurchaseCache.RevokedTransactionMeta]
    func recordRevokedTransactionMeta(_ meta: [UInt64: PurchaseCache.RevokedTransactionMeta])
    func removeRevokedTransactionMeta(_ ids: Set<UInt64>)
    func hasUnmappedRevokedTransactionIDs() -> Bool

    func getRawActiveSourceVersions() -> [String: PurchaseCache.PersistedSourceVersion]
    func getActiveSourceVersions() -> [String: PurchaseCache.PersistedSourceVersion]
    func setActiveSourceVersions(_ versions: [String: PurchaseCache.PersistedSourceVersion])

    func getRawSnapshotEpoch() -> UInt64
    func getSnapshotEpoch() -> UInt64
    func setSnapshotEpoch(_ epoch: UInt64)

    func getRawNamespaceVersion() -> UInt64
    func getNamespaceVersion() -> UInt64
    func setNamespaceVersion(_ version: UInt64)

    func getKnownGraceDeadlines() -> [UInt64: PurchaseCache.GraceDeadlineRecord]
    func recordKnownGraceDeadlines(_ deadlines: [UInt64: PurchaseCache.GraceDeadlineRecord])

    func getEntitlementLedger() -> PurchaseCache.EntitlementLedger?
    func setEntitlementLedger(_ ledger: PurchaseCache.EntitlementLedger)

    func getRawChainNegativeWatermarks() -> [String: PurchaseCache.ChainNegativeWatermark]
    func getChainNegativeWatermarks() -> [String: PurchaseCache.ChainNegativeWatermark]
    func recordChainNegativeWatermarks(_ watermarks: [String: PurchaseCache.ChainNegativeWatermark])
    func removeChainNegativeWatermarks(_ storageKeys: Set<String>)

    func getRawRevokedReversals() -> [UInt64: Date]
    func getRevokedReversals() -> [UInt64: Date]
    func recordRevokedReversals(_ reversals: [UInt64: Date])
    func removeRevokedReversals(_ ids: Set<UInt64>)

    func getRawUpgradedTransactionIDs() -> Set<UInt64>
    func getUpgradedTransactionIDs() -> Set<UInt64>
    func recordUpgradedTransactionIDs(_ ids: Set<UInt64>)

    func getRawResetGeneration() -> UInt64
    func getResetGeneration() -> UInt64
    func setResetGeneration(_ generation: UInt64)

    /// 清理可挥发耐久数据并单调递增纪元与命名空间版本（返回实际回读的原始版本，R8 P0-4）。
    @discardableResult
    func advanceEpochsForReset() -> (snapshotEpoch: UInt64, namespaceVersion: UInt64)
}

/// 为自定义 `PurchaseCacheProtocol`（无论类实例重建、值类型还是跨进程重启）提供的命名空间持久化附属耐久层（R6 P1-6）。
final class PersistentSidecarDurabilityStore: PurchaseCacheDurabilityBacking {
    private let hostNamespace: String
    private let backingCache: PurchaseCache

    init(namespace: String, userDefaults: UserDefaultsProtocol = UserDefaults.standard) {
        self.hostNamespace = namespace
        let sidecarConfig = StoreKitConfiguration(namespace: namespace + ".customDurability")
        // 附属耐久层严禁迁移或删除宿主无命名空间旧键（R8 P1-7）。
        self.backingCache = PurchaseCache(userDefaults: userDefaults, config: sidecarConfig, skipLegacyMigration: true)
    }

    var isConcretePurchaseCache: Bool { false }
    var hasExplicitLifetimeDecision: Bool {
        backingCache.getEntitlementLedger()?.hasExplicitLifetimeDecision ?? false
    }

    func getRawRevokedTransactionIDs() -> Set<UInt64> { backingCache.getRawRevokedTransactionIDs() }
    func getRevokedTransactionIDs() -> Set<UInt64> { backingCache.getRevokedTransactionIDs() }
    func recordRevokedTransactionIDs(_ ids: Set<UInt64>) { backingCache.recordRevokedTransactionIDs(ids) }
    func removeRevokedTransactionIDs(_ ids: Set<UInt64>) { backingCache.removeRevokedTransactionIDs(ids) }

    func getRawRevokedTransactionMeta() -> [UInt64: PurchaseCache.RevokedTransactionMeta] { backingCache.getRawRevokedTransactionMeta() }
    func getRevokedTransactionMeta() -> [UInt64: PurchaseCache.RevokedTransactionMeta] { backingCache.getRevokedTransactionMeta() }
    func recordRevokedTransactionMeta(_ meta: [UInt64: PurchaseCache.RevokedTransactionMeta]) { backingCache.recordRevokedTransactionMeta(meta) }
    func removeRevokedTransactionMeta(_ ids: Set<UInt64>) { backingCache.removeRevokedTransactionMeta(ids) }
    func hasUnmappedRevokedTransactionIDs() -> Bool { backingCache.hasUnmappedRevokedTransactionIDs() }

    func getRawActiveSourceVersions() -> [String: PurchaseCache.PersistedSourceVersion] { backingCache.getRawActiveSourceVersions() }
    func getActiveSourceVersions() -> [String: PurchaseCache.PersistedSourceVersion] { backingCache.getActiveSourceVersions() }
    func setActiveSourceVersions(_ versions: [String: PurchaseCache.PersistedSourceVersion]) { backingCache.setActiveSourceVersions(versions) }

    func getRawSnapshotEpoch() -> UInt64 { backingCache.getRawSnapshotEpoch() }
    func getSnapshotEpoch() -> UInt64 { backingCache.getSnapshotEpoch() }
    func setSnapshotEpoch(_ epoch: UInt64) { backingCache.setSnapshotEpoch(epoch) }

    func getRawNamespaceVersion() -> UInt64 { backingCache.getRawNamespaceVersion() }
    func getNamespaceVersion() -> UInt64 { backingCache.getNamespaceVersion() }
    func setNamespaceVersion(_ version: UInt64) { backingCache.setNamespaceVersion(version) }

    func getKnownGraceDeadlines() -> [UInt64: PurchaseCache.GraceDeadlineRecord] { backingCache.getKnownGraceDeadlines() }
    func recordKnownGraceDeadlines(_ deadlines: [UInt64: PurchaseCache.GraceDeadlineRecord]) { backingCache.recordKnownGraceDeadlines(deadlines) }

    func getEntitlementLedger() -> PurchaseCache.EntitlementLedger? { backingCache.getEntitlementLedger() }
    func setEntitlementLedger(_ ledger: PurchaseCache.EntitlementLedger) {
        // 仅写入附属账本；原始版本键由提交路径在账本精确回读后再推进并独立回读（R8 P1-4）。
        backingCache.setEntitlementLedger(ledger)
    }

    func getRawChainNegativeWatermarks() -> [String: PurchaseCache.ChainNegativeWatermark] { backingCache.getRawChainNegativeWatermarks() }
    func getChainNegativeWatermarks() -> [String: PurchaseCache.ChainNegativeWatermark] { backingCache.getChainNegativeWatermarks() }
    func recordChainNegativeWatermarks(_ watermarks: [String: PurchaseCache.ChainNegativeWatermark]) { backingCache.recordChainNegativeWatermarks(watermarks) }
    func removeChainNegativeWatermarks(_ storageKeys: Set<String>) { backingCache.removeChainNegativeWatermarks(storageKeys) }

    func getRawRevokedReversals() -> [UInt64: Date] { backingCache.getRawRevokedReversals() }
    func getRevokedReversals() -> [UInt64: Date] { backingCache.getRevokedReversals() }
    func recordRevokedReversals(_ reversals: [UInt64: Date]) { backingCache.recordRevokedReversals(reversals) }
    func removeRevokedReversals(_ ids: Set<UInt64>) { backingCache.removeRevokedReversals(ids) }

    func getRawUpgradedTransactionIDs() -> Set<UInt64> { backingCache.getRawUpgradedTransactionIDs() }
    func getUpgradedTransactionIDs() -> Set<UInt64> { backingCache.getUpgradedTransactionIDs() }
    func recordUpgradedTransactionIDs(_ ids: Set<UInt64>) { backingCache.recordUpgradedTransactionIDs(ids) }

    func getRawResetGeneration() -> UInt64 { backingCache.getRawResetGeneration() }
    func getResetGeneration() -> UInt64 { backingCache.getResetGeneration() }
    func setResetGeneration(_ generation: UInt64) { backingCache.setResetGeneration(generation) }

    @discardableResult
    func advanceEpochsForReset() -> (snapshotEpoch: UInt64, namespaceVersion: UInt64) {
        NamespaceResetRegistry.shared.bump(for: hostNamespace)
        return backingCache.advanceEpochsForReset()
    }
}

enum CustomCacheDurabilityFactory {
    static func backing(
        for cache: any PurchaseCacheProtocol,
        config: StoreKitConfiguration,
        sidecarUserDefaults: UserDefaultsProtocol = UserDefaults.standard
    ) -> any PurchaseCacheDurabilityBacking {
        if let concrete = cache as? PurchaseCache {
            return concrete
        }
        return PersistentSidecarDurabilityStore(namespace: config.namespace, userDefaults: sidecarUserDefaults)
    }
}

public final class PurchaseCache: PurchaseCacheProtocol, PurchaseCacheDurabilityBacking {
    private let userDefaults: UserDefaultsProtocol
    private let config: StoreKitConfiguration

    public convenience init(userDefaults: UserDefaultsProtocol = UserDefaults.standard, config: StoreKitConfiguration = .current) {
        self.init(userDefaults: userDefaults, config: config, skipLegacyMigration: false)
    }

    internal init(userDefaults: UserDefaultsProtocol, config: StoreKitConfiguration, skipLegacyMigration: Bool) {
        self.userDefaults = userDefaults
        self.config = config
        if !skipLegacyMigration {
            Self.migrateLegacyKeys(into: userDefaults, config: config)
        }
    }

    // MARK: - Legacy key migration

    /// 把上线版本使用的无命名空间旧 key 一次性迁移到当前配置的命名空间目标 key。
    /// 仅当迁移尚未完成且目标 key 尚无值时复制；回读验证值一致后再删除旧 key，避免重复迁移或清理后重新导入。
    private static func legacyKeyPairs(for config: StoreKitConfiguration) -> [(legacy: String, destination: String)] {
        [
            ("lastSuccessfulValidation", config.lastValidationKey),
            ("lastValidPurchases", config.lastValidPurchasesKey),
            ("offlineGracePeriod", config.offlineGracePeriodKey),
            ("cachedUserStatus", config.cachedUserStatusKey),
            ("lastLoginRejection", config.lastLoginRejectionKey),
            ("lastForegroundCheck", config.lastForegroundCheckKey)
        ]
    }

    private static func migrateLegacyKeys(into userDefaults: UserDefaultsProtocol, config: StoreKitConfiguration) {
        guard !userDefaults.bool(forKey: config.legacyMigrationCompletedKey) else { return }
        var handledKeys = Set(userDefaults.stringArray(forKey: config.migratedLegacyKeysKey) ?? [])
        var allSucceeded = true
        for (legacyKey, destinationKey) in legacyKeyPairs(for: config) {
            if handledKeys.contains(legacyKey) { continue }
            if userDefaults.object(forKey: destinationKey) != nil {
                // 目标键已存在：标记该旧键已处理，避免 clearAllCache 后回流（P2-06 / test14）。
                handledKeys.insert(legacyKey)
                continue
            }
            guard let legacyValue = userDefaults.object(forKey: legacyKey) else {
                handledKeys.insert(legacyKey)
                continue
            }
            userDefaults.set(legacyValue, forKey: destinationKey)
            // 仅在复制值可回读且相等时删除旧 key，保证迁移可重入且不丢数据。
            if let copied = userDefaults.object(forKey: destinationKey),
               Self.migratedValuesEqual(legacyValue, copied) {
                userDefaults.removeObject(forKey: legacyKey)
                handledKeys.insert(legacyKey)
            } else {
                allSucceeded = false
            }
        }
        userDefaults.set(Array(handledKeys).sorted(), forKey: config.migratedLegacyKeysKey)
        if allSucceeded {
            userDefaults.set(true, forKey: config.legacyMigrationCompletedKey)
        }
    }

    private static func migratedValuesEqual(_ lhs: Any, _ rhs: Any) -> Bool {
        if let l = lhs as? String, let r = rhs as? String { return l == r }
        if let l = lhs as? [String], let r = rhs as? [String] { return l == r }
        if let l = lhs as? Date, let r = rhs as? Date {
            return abs(l.timeIntervalSince1970 - r.timeIntervalSince1970) < 0.001
        }
        if let l = lhs as? NSNumber, let r = rhs as? NSNumber { return l == r }
        return (lhs as? NSObject)?.isEqual(rhs) ?? false
    }

    /// 兼容历史上以 `Date` 或正数 epoch `Double`/`NSNumber` 写入的缓存时间。
    private static func storedDate(_ raw: Any?) -> Date? {
        if let date = raw as? Date {
            return date.timeIntervalSinceReferenceDate.isFinite ? date : nil
        }
        guard let number = raw as? NSNumber,
              number.doubleValue.isFinite,
              number.doubleValue > 0 else { return nil }
        return Date(timeIntervalSince1970: number.doubleValue)
    }

    // MARK: - Purchase History
    
    public func getLastValidPurchases() -> Set<String> {
        let array = userDefaults.stringArray(forKey: config.lastValidPurchasesKey) ?? []
        return Set(array)
    }
    
    public func setLastValidPurchases(_ purchases: Set<String>) {
        setLastValidPurchasesRaw(purchases)
        if getLastValidPurchases() == purchases, let existing = getEntitlementLedger() {
            let synced = EntitlementLedger(
                namespaceVersion: existing.namespaceVersion,
                snapshotEpoch: existing.snapshotEpoch,
                purchases: Array(purchases).sorted(),
                hasExplicitLifetimeDecision: existing.hasExplicitLifetimeDecision,
                hasLifetime: existing.hasLifetime,
                sources: existing.sources,
                revokedMeta: existing.revokedMeta,
                knownGraceDeadlines: existing.knownGraceDeadlines,
                lastSubscriptionValidationTime: existing.lastSubscriptionValidationTime,
                chainNegativeWatermarks: existing.chainNegativeWatermarks,
                revokedReversals: existing.revokedReversals,
                upgradedTransactionIDs: existing.upgradedTransactionIDs,
                resetGeneration: existing.resetGeneration
            )
            setEntitlementLedger(synced)
        }
    }

    /// 供 `StoreKitManager` 提交阶段写旧分键使用：不中途改写已提交账本，由提交尾部的原子账本写入统一落盘（R6 P1-2）。
    func setLastValidPurchasesRaw(_ purchases: Set<String>) {
        userDefaults.set(Array(purchases), forKey: config.lastValidPurchasesKey)
        logCacheOperation("Set last valid purchases: \(purchases)")
    }
    
    // MARK: - Validation Time
    
    public func getLastValidationTime() -> Date? {
        Self.storedDate(userDefaults.object(forKey: config.lastValidationKey))
    }
    
    public func setLastValidationTime(_ date: Date?) {
        setLastValidationTimeRaw(date)
        let updatedEpoch = getLastValidationTime()?.timeIntervalSince1970
        let matchesExpected: Bool
        if let target = date?.timeIntervalSince1970 {
            matchesExpected = updatedEpoch.map { abs($0 - target) < 0.001 } ?? false
        } else {
            matchesExpected = updatedEpoch == nil
        }
        if matchesExpected, let existing = getEntitlementLedger() {
            var adjustedSources: [String: PersistedSourceVersion] = [:]
            for (k, src) in existing.sources {
                let clampedVerified: Date? = {
                    guard let sv = src.lastVerifiedAt, let d = date else { return nil }
                    return min(sv, d)
                }()
                adjustedSources[k] = PersistedSourceVersion(
                    productID: src.productID,
                    ownershipKind: src.ownershipKind,
                    chainID: src.chainID,
                    id: src.id,
                    purchaseDate: src.purchaseDate,
                    expirationDate: src.expirationDate,
                    signedDate: src.signedDate,
                    graceObservedAt: src.graceObservedAt,
                    gracePeriodExpirationDate: src.gracePeriodExpirationDate,
                    graceVerifiedSignedDate: src.graceVerifiedSignedDate,
                    lastVerifiedAt: clampedVerified
                )
            }
            let synced = EntitlementLedger(
                namespaceVersion: existing.namespaceVersion,
                snapshotEpoch: existing.snapshotEpoch,
                purchases: existing.purchases,
                hasExplicitLifetimeDecision: existing.hasExplicitLifetimeDecision,
                hasLifetime: existing.hasLifetime,
                sources: adjustedSources,
                revokedMeta: existing.revokedMeta,
                knownGraceDeadlines: existing.knownGraceDeadlines,
                lastSubscriptionValidationTime: date,
                chainNegativeWatermarks: existing.chainNegativeWatermarks,
                revokedReversals: existing.revokedReversals,
                upgradedTransactionIDs: existing.upgradedTransactionIDs,
                resetGeneration: existing.resetGeneration
            )
            setEntitlementLedger(synced)
        }
    }

    /// 供 `StoreKitManager` 提交阶段写验证时间键使用：不中途改写已提交账本（R7 P1-5）。
    func setLastValidationTimeRaw(_ date: Date?) {
        let previousEpoch = getLastValidationTime()?.timeIntervalSince1970
        if let date = date {
            userDefaults.set(date.timeIntervalSince1970, forKey: config.lastValidationKey)
            logCacheOperation("Set last validation time: \(date)")
        } else {
            userDefaults.removeObject(forKey: config.lastValidationKey)
            logCacheOperation("Cleared last validation time")
        }
        let updatedEpoch = getLastValidationTime()?.timeIntervalSince1970
        let matchesExpected: Bool
        if let target = date?.timeIntervalSince1970 {
            matchesExpected = updatedEpoch.map { abs($0 - target) < 0.001 } ?? false
        } else {
            matchesExpected = updatedEpoch == nil
        }
        // 仅在写入/清除实际改变持久化验证时间且与预期一致时才重置瞬态宽限上界，
        // 同时保留历史已观察过期时间戳记录，防止写入 T2 后回写 T1 复活（R5 P2-2）。
        if matchesExpected && updatedEpoch != previousEpoch {
            NamespaceMonotonicClockStore.shared.resetTransientCaps(for: config.lastValidationKey)
        }
    }
    
    // MARK: - User Status Cache
    
    public func getCachedUserStatus() -> UserSubscriptionStatus? {
        guard let statusString = userDefaults.string(forKey: config.cachedUserStatusKey) else {
            return nil
        }
        
        switch statusString {
        case "newUser": return .newUser
        case "activeSubscriber": return .activeSubscriber
        case "expiredSubscriber": return .expiredSubscriber
        case "cancelledSubscriber": return .cancelledSubscriber
        case "trialUser": return .trialUser
        default:
            logCacheOperation("Unknown cached status: \(statusString), returning nil")
            return nil
        }
    }
    
    public func setCachedUserStatus(_ status: UserSubscriptionStatus) {
        let statusString: String
        switch status {
        case .newUser: statusString = "newUser"
        case .activeSubscriber: statusString = "activeSubscriber"
        case .expiredSubscriber: statusString = "expiredSubscriber"
        case .cancelledSubscriber: statusString = "cancelledSubscriber"
        case .trialUser: statusString = "trialUser"
        }
        userDefaults.set(statusString, forKey: config.cachedUserStatusKey)
        logCacheOperation("Set cached user status: \(statusString)")
    }
    
    // MARK: - Login Protection
    
    public func getLastLoginRejectionTime() -> Date? {
        Self.storedDate(userDefaults.object(forKey: config.lastLoginRejectionKey))
    }
    
    public func setLastLoginRejectionTime(_ date: Date?) {
        if let date = date {
            userDefaults.set(date.timeIntervalSince1970, forKey: config.lastLoginRejectionKey)
            logCacheOperation("Set last login rejection time: \(date)")
        } else {
            userDefaults.removeObject(forKey: config.lastLoginRejectionKey)
            logCacheOperation("Cleared last login rejection time")
        }
    }
    
    public func isInLoginCooldown() -> Bool {
        guard let lastRejection = getLastLoginRejectionTime() else { return false }
        guard config.loginCooldownPeriod.isFinite, config.loginCooldownPeriod > 0 else { return false }
        let elapsed = Date().timeIntervalSince(lastRejection)
        // 时钟回拨（elapsed < 0）不得将冷却期永久锁死。
        return elapsed >= 0 && elapsed < config.loginCooldownPeriod
    }
    
    // MARK: - Foreground Check
    
    public func getLastForegroundCheckTime() -> Date? {
        Self.storedDate(userDefaults.object(forKey: config.lastForegroundCheckKey))
    }
    
    public func setLastForegroundCheckTime(_ date: Date?) {
        if let date = date {
            userDefaults.set(date.timeIntervalSince1970, forKey: config.lastForegroundCheckKey)
            logCacheOperation("Set last foreground check time: \(date)")
        } else {
            userDefaults.removeObject(forKey: config.lastForegroundCheckKey)
            logCacheOperation("Cleared last foreground check time")
        }
    }
    
    // MARK: - Subscription History (separate from current entitlement IDs)

    public func getSubscriptionHistory() -> Set<String> {
        let array = userDefaults.stringArray(forKey: config.subscriptionHistoryKey) ?? []
        return Set(array)
    }

    /// 仅累加订阅历史：已记录的不会被移除，确保过期/取消用户的购买身份不被抹除。
    public func recordSubscriptionHistory(_ productIDs: Set<String>) {
        guard !productIDs.isEmpty else { return }
        let merged = getSubscriptionHistory().union(productIDs)
        userDefaults.set(Array(merged), forKey: config.subscriptionHistoryKey)
        logCacheOperation("Recorded subscription history: \(merged)")
    }

    public func clearSubscriptionHistory() {
        userDefaults.removeObject(forKey: config.subscriptionHistoryKey)
    }

    // MARK: - Lifetime Entitlement (durable, non-expiring)

    public func hasLifetimeEntitlement() -> Bool {
        userDefaults.bool(forKey: config.lifetimeEntitlementKey)
    }

    public func setLifetimeEntitlement(_ entitlement: Bool) {
        setLifetimeEntitlementRaw(entitlement)
        if hasExplicitLifetimeDecision && hasLifetimeEntitlement() == entitlement,
           let existing = getEntitlementLedger() {
            let synced = EntitlementLedger(
                namespaceVersion: existing.namespaceVersion,
                snapshotEpoch: existing.snapshotEpoch,
                purchases: existing.purchases,
                hasExplicitLifetimeDecision: true,
                hasLifetime: entitlement,
                sources: existing.sources,
                revokedMeta: existing.revokedMeta,
                knownGraceDeadlines: existing.knownGraceDeadlines,
                lastSubscriptionValidationTime: existing.lastSubscriptionValidationTime,
                chainNegativeWatermarks: existing.chainNegativeWatermarks,
                revokedReversals: existing.revokedReversals,
                upgradedTransactionIDs: existing.upgradedTransactionIDs,
                resetGeneration: existing.resetGeneration
            )
            setEntitlementLedger(synced)
        }
    }

    /// 供 `StoreKitManager` 提交阶段写旧终身键使用：不中途改写已提交账本（R6 P1-2）。
    func setLifetimeEntitlementRaw(_ entitlement: Bool) {
        // 通过 Any? 重载写入 Bool（显式区分 false 与未迁移 nil），保证所有 UserDefaults 写入代理可观测。
        userDefaults.set(entitlement as Any, forKey: config.lifetimeEntitlementKey)
        logCacheOperation("Set lifetime entitlement: \(entitlement)")
    }

    /// 是否曾对终身标记做出显式写入（true 或 false）；nil 代表尚未写入的旧格式缓存。
    var hasExplicitLifetimeDecision: Bool {
        userDefaults.object(forKey: config.lifetimeEntitlementKey) != nil
    }

    // MARK: - Revoked Transaction IDs, Metadata, Grace Deadlines & Atomic Ledger (internal durability)

    struct RevokedTransactionMeta: Codable, Equatable, Sendable {
        let productID: String
        let signedDate: Date?
    }

    struct GraceDeadlineRecord: Codable, Equatable, Sendable {
        let graceObservedAt: Date?
        let gracePeriodExpirationDate: Date?
        /// 已验证的续订信息/交易签名版本时间：仅严格更新的可信证据才能覆盖既有宽限截止时间（R6 P1-4）。
        let verifiedSignedDate: Date?

        init(
            graceObservedAt: Date? = nil,
            gracePeriodExpirationDate: Date? = nil,
            verifiedSignedDate: Date? = nil
        ) {
            self.graceObservedAt = graceObservedAt
            self.gracePeriodExpirationDate = gracePeriodExpirationDate
            self.verifiedSignedDate = verifiedSignedDate
        }
    }

    struct PersistedSourceVersion: Codable, Equatable, Sendable {
        let productID: String
        let ownershipKind: Int
        let chainID: UInt64?
        let id: UInt64?
        let purchaseDate: Date?
        let expirationDate: Date?
        let signedDate: Date?
        let graceObservedAt: Date?
        let gracePeriodExpirationDate: Date?
        /// 宽限截止时间对应的已验证 `renewalInfo.signedDate`（独立于交易自身 `signedDate`，R8 P0-7）。
        let graceVerifiedSignedDate: Date?
        /// 该独立来源自身最近一次被权威交付/完整扫描确认的验证时间（独立于全局旧离线时间，R11 P1-4）。
        let lastVerifiedAt: Date?

        init(
            productID: String,
            ownershipKind: Int,
            chainID: UInt64?,
            id: UInt64?,
            purchaseDate: Date?,
            expirationDate: Date? = nil,
            signedDate: Date? = nil,
            graceObservedAt: Date? = nil,
            gracePeriodExpirationDate: Date? = nil,
            graceVerifiedSignedDate: Date? = nil,
            lastVerifiedAt: Date? = nil
        ) {
            self.productID = productID
            self.ownershipKind = ownershipKind
            self.chainID = chainID
            self.id = id
            self.purchaseDate = purchaseDate
            self.expirationDate = expirationDate
            self.signedDate = signedDate
            self.graceObservedAt = graceObservedAt
            self.gracePeriodExpirationDate = gracePeriodExpirationDate
            self.graceVerifiedSignedDate = graceVerifiedSignedDate
            self.lastVerifiedAt = lastVerifiedAt
        }

        var storageKey: String {
            "\(productID)|\(ownershipKind)|\(chainID.map(String.init) ?? "_")"
        }
    }

    /// 交易链级负版本水位线：保存每条 `(productID, ownershipKind, chainID)` 链上已确认的最新负交易版本与类型
    /// （过期 / 升级 / 退款），阻止同链旧正交易或跨重启同版本升级交易重放复活（R9 P0-3 / R8 P0-2）。
    struct ChainNegativeWatermark: Codable, Equatable, Sendable {
        enum NegativeKind: String, Codable, Equatable, Sendable {
            case expired
            case upgraded
            case revoked

            var precedence: Int {
                switch self {
                case .expired: return 0
                case .upgraded: return 1
                case .revoked: return 2
                }
            }
        }

        let productID: String
        let ownershipKind: Int
        let chainID: UInt64?
        let id: UInt64?
        let purchaseDate: Date?
        let expirationDate: Date?
        let signedDate: Date?
        let kind: NegativeKind

        var isRevocation: Bool { kind == .revoked }
        var isUpgraded: Bool { kind == .upgraded }

        init(
            productID: String,
            ownershipKind: Int,
            chainID: UInt64?,
            id: UInt64?,
            purchaseDate: Date?,
            expirationDate: Date?,
            signedDate: Date?,
            kind: NegativeKind
        ) {
            self.productID = productID
            self.ownershipKind = ownershipKind
            self.chainID = chainID
            self.id = id
            self.purchaseDate = purchaseDate
            self.expirationDate = expirationDate
            self.signedDate = signedDate
            self.kind = kind
        }

        private enum CodingKeys: String, CodingKey {
            case productID, ownershipKind, chainID, id, purchaseDate, expirationDate, signedDate, kind, isRevocation
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.productID = try c.decode(String.self, forKey: .productID)
            self.ownershipKind = try c.decode(Int.self, forKey: .ownershipKind)
            self.chainID = try c.decodeIfPresent(UInt64.self, forKey: .chainID)
            self.id = try c.decodeIfPresent(UInt64.self, forKey: .id)
            self.purchaseDate = try c.decodeIfPresent(Date.self, forKey: .purchaseDate)
            self.expirationDate = try c.decodeIfPresent(Date.self, forKey: .expirationDate)
            self.signedDate = try c.decodeIfPresent(Date.self, forKey: .signedDate)
            if let decodedKind = try c.decodeIfPresent(NegativeKind.self, forKey: .kind) {
                self.kind = decodedKind
            } else {
                let legacyRev = try c.decodeIfPresent(Bool.self, forKey: .isRevocation) ?? false
                self.kind = legacyRev ? .revoked : .expired
            }
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(productID, forKey: .productID)
            try c.encode(ownershipKind, forKey: .ownershipKind)
            try c.encodeIfPresent(chainID, forKey: .chainID)
            try c.encodeIfPresent(id, forKey: .id)
            try c.encodeIfPresent(purchaseDate, forKey: .purchaseDate)
            try c.encodeIfPresent(expirationDate, forKey: .expirationDate)
            try c.encodeIfPresent(signedDate, forKey: .signedDate)
            try c.encode(kind, forKey: .kind)
        }

        var storageKey: String {
            "\(productID)|\(ownershipKind)|\(chainID.map(String.init) ?? "_")"
        }
    }

    struct EntitlementLedger: Codable, Equatable, Sendable {
        let namespaceVersion: UInt64
        let snapshotEpoch: UInt64
        let purchases: [String]
        let hasExplicitLifetimeDecision: Bool
        let hasLifetime: Bool
        let sources: [String: PersistedSourceVersion]
        let revokedMeta: [UInt64: RevokedTransactionMeta]
        let knownGraceDeadlines: [UInt64: GraceDeadlineRecord]
        let lastSubscriptionValidationTime: Date?
        let chainNegativeWatermarks: [String: ChainNegativeWatermark]
        let revokedReversals: [UInt64: Date]
        /// 独立持久化的已升级交易 ID 集合（不随同链退款解除而丢失，R11 P0-2）。
        let upgradedTransactionIDs: [UInt64]
        /// 显式重置代次（仅随显式清理单调递增，区分重置与普通提交版本滞后，R11 P0-5）。
        let resetGeneration: UInt64

        init(
            namespaceVersion: UInt64,
            snapshotEpoch: UInt64,
            purchases: [String],
            hasExplicitLifetimeDecision: Bool,
            hasLifetime: Bool,
            sources: [String: PersistedSourceVersion],
            revokedMeta: [UInt64: RevokedTransactionMeta],
            knownGraceDeadlines: [UInt64: GraceDeadlineRecord],
            lastSubscriptionValidationTime: Date?,
            chainNegativeWatermarks: [String: ChainNegativeWatermark] = [:],
            revokedReversals: [UInt64: Date] = [:],
            upgradedTransactionIDs: [UInt64] = [],
            resetGeneration: UInt64 = 0
        ) {
            self.namespaceVersion = namespaceVersion
            self.snapshotEpoch = snapshotEpoch
            self.purchases = purchases
            self.hasExplicitLifetimeDecision = hasExplicitLifetimeDecision
            self.hasLifetime = hasLifetime
            self.sources = sources
            self.revokedMeta = revokedMeta
            self.knownGraceDeadlines = knownGraceDeadlines
            self.lastSubscriptionValidationTime = lastSubscriptionValidationTime
            self.chainNegativeWatermarks = chainNegativeWatermarks
            self.revokedReversals = revokedReversals
            self.upgradedTransactionIDs = upgradedTransactionIDs
            self.resetGeneration = resetGeneration
        }

        private enum CodingKeys: String, CodingKey {
            case namespaceVersion, snapshotEpoch, purchases, hasExplicitLifetimeDecision, hasLifetime
            case sources, revokedMeta, knownGraceDeadlines, lastSubscriptionValidationTime
            case chainNegativeWatermarks, revokedReversals, upgradedTransactionIDs, resetGeneration
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.namespaceVersion = try c.decode(UInt64.self, forKey: .namespaceVersion)
            self.snapshotEpoch = try c.decode(UInt64.self, forKey: .snapshotEpoch)
            self.purchases = try c.decode([String].self, forKey: .purchases)
            self.hasExplicitLifetimeDecision = try c.decode(Bool.self, forKey: .hasExplicitLifetimeDecision)
            self.hasLifetime = try c.decode(Bool.self, forKey: .hasLifetime)
            self.sources = try c.decode([String: PersistedSourceVersion].self, forKey: .sources)
            self.revokedMeta = try c.decode([UInt64: RevokedTransactionMeta].self, forKey: .revokedMeta)
            self.knownGraceDeadlines = try c.decode([UInt64: GraceDeadlineRecord].self, forKey: .knownGraceDeadlines)
            self.lastSubscriptionValidationTime = try c.decodeIfPresent(Date.self, forKey: .lastSubscriptionValidationTime)
            self.chainNegativeWatermarks = try c.decodeIfPresent([String: ChainNegativeWatermark].self, forKey: .chainNegativeWatermarks) ?? [:]
            self.revokedReversals = try c.decodeIfPresent([UInt64: Date].self, forKey: .revokedReversals) ?? [:]
            self.upgradedTransactionIDs = try c.decodeIfPresent([UInt64].self, forKey: .upgradedTransactionIDs) ?? []
            self.resetGeneration = try c.decodeIfPresent(UInt64.self, forKey: .resetGeneration) ?? 0
        }
    }

    var isConcretePurchaseCache: Bool { true }

    /// 仅读取 `revokedTransactionIDsKey` 中的原始 ID 集合，供写入回读校验检测分键半写入（R4 P1-3）。
    func getRawRevokedTransactionIDs() -> Set<UInt64> {
        let strings = userDefaults.stringArray(forKey: config.revokedTransactionIDsKey) ?? []
        return Set(strings.compactMap { UInt64($0) })
    }

    func getRevokedTransactionIDs() -> Set<UInt64> {
        let fromIDs = getRawRevokedTransactionIDs()
        // 合并撤销元数据与原子账本中的全部交易 ID：即便 revokedTransactionIDsKey 写入失败而元数据/账本写入成功，
        // 仍将其视为独立有效的撤销墓碑（R4 P0-2 / R5 P0-3）。
        let fromMeta = Set(getRevokedTransactionMeta().keys)
        return fromIDs.union(fromMeta)
    }

    func hasUnmappedRevokedTransactionIDs() -> Bool {
        !getRawRevokedTransactionIDs().subtracting(Set(getRevokedTransactionMeta().keys)).isEmpty
    }

    func recordRevokedTransactionIDs(_ ids: Set<UInt64>) {
        guard !ids.isEmpty else { return }
        let merged = getRevokedTransactionIDs().union(ids)
        userDefaults.set(merged.map { String($0) }.sorted(), forKey: config.revokedTransactionIDsKey)
    }

    func removeRevokedTransactionIDs(_ ids: Set<UInt64>) {
        guard !ids.isEmpty else { return }
        let remaining = getRevokedTransactionIDs().subtracting(ids)
        if remaining.isEmpty {
            userDefaults.removeObject(forKey: config.revokedTransactionIDsKey)
        } else {
            userDefaults.set(remaining.map { String($0) }.sorted(), forKey: config.revokedTransactionIDsKey)
        }
    }

    /// 仅读取 `revokedTransactionMetaKey` 原始键，供写入回读校验检测半写入。
    func getRawRevokedTransactionMeta() -> [UInt64: RevokedTransactionMeta] {
        guard let raw = userDefaults.object(forKey: config.revokedTransactionMetaKey) as? [String: [String: String]] else {
            return [:]
        }
        var result: [UInt64: RevokedTransactionMeta] = [:]
        for (idStr, entry) in raw {
            guard let id = UInt64(idStr), let productID = entry["productID"], !productID.isEmpty else { continue }
            let signedDate = entry["signedDate"]
                .flatMap { Double($0) }
                .flatMap { $0.isFinite && $0 > 0 ? Date(timeIntervalSince1970: $0) : nil }
            result[id] = RevokedTransactionMeta(productID: productID, signedDate: signedDate)
        }
        return result
    }

    func getRevokedTransactionMeta() -> [UInt64: RevokedTransactionMeta] {
        var result = getRawRevokedTransactionMeta()
        if let ledgerMeta = getEntitlementLedger()?.revokedMeta {
            for (id, value) in ledgerMeta {
                if let existing = result[id], let es = existing.signedDate, let ns = value.signedDate, es >= ns {
                    continue
                }
                result[id] = value
            }
        }
        return result
    }

    func recordRevokedTransactionMeta(_ meta: [UInt64: RevokedTransactionMeta]) {
        guard !meta.isEmpty else { return }
        var merged = getRawRevokedTransactionMeta()
        for (id, value) in meta {
            if let existing = merged[id], let es = existing.signedDate, let ns = value.signedDate, es >= ns {
                continue
            }
            merged[id] = value
        }
        var encoded: [String: [String: String]] = [:]
        for (id, value) in merged {
            var entry: [String: String] = ["productID": value.productID]
            if let signedDate = value.signedDate, signedDate.timeIntervalSince1970.isFinite {
                entry["signedDate"] = String(signedDate.timeIntervalSince1970)
            }
            encoded[String(id)] = entry
        }
        userDefaults.set(encoded, forKey: config.revokedTransactionMetaKey)
    }

    func removeRevokedTransactionMeta(_ ids: Set<UInt64>) {
        guard !ids.isEmpty else { return }
        var remaining = getRawRevokedTransactionMeta()
        for id in ids { remaining.removeValue(forKey: id) }
        if remaining.isEmpty {
            userDefaults.removeObject(forKey: config.revokedTransactionMetaKey)
        } else {
            var encoded: [String: [String: String]] = [:]
            for (id, value) in remaining {
                var entry: [String: String] = ["productID": value.productID]
                if let signedDate = value.signedDate, signedDate.timeIntervalSince1970.isFinite {
                    entry["signedDate"] = String(signedDate.timeIntervalSince1970)
                }
                encoded[String(id)] = entry
            }
            userDefaults.set(encoded, forKey: config.revokedTransactionMetaKey)
        }
        if let existing = getEntitlementLedger() {
            var updatedMeta = existing.revokedMeta
            for id in ids { updatedMeta.removeValue(forKey: id) }
            let synced = EntitlementLedger(
                namespaceVersion: existing.namespaceVersion,
                snapshotEpoch: existing.snapshotEpoch,
                purchases: existing.purchases,
                hasExplicitLifetimeDecision: existing.hasExplicitLifetimeDecision,
                hasLifetime: existing.hasLifetime,
                sources: existing.sources,
                revokedMeta: updatedMeta,
                knownGraceDeadlines: existing.knownGraceDeadlines,
                lastSubscriptionValidationTime: existing.lastSubscriptionValidationTime,
                chainNegativeWatermarks: existing.chainNegativeWatermarks,
                revokedReversals: existing.revokedReversals,
                upgradedTransactionIDs: existing.upgradedTransactionIDs,
                resetGeneration: existing.resetGeneration
            )
            setEntitlementLedger(synced)
        }
    }

    func getRawSnapshotEpoch() -> UInt64 {
        guard let str = userDefaults.string(forKey: config.snapshotEpochKey),
              let val = UInt64(str) else { return 0 }
        return val
    }

    func getSnapshotEpoch() -> UInt64 {
        let rawEpoch = getRawSnapshotEpoch()
        let ledgerEpoch = getEntitlementLedger()?.snapshotEpoch ?? 0
        return max(rawEpoch, ledgerEpoch)
    }

    func setSnapshotEpoch(_ epoch: UInt64) {
        // 直接比较原始键而非含账本的最大值，确保写入账本后原始键也能同步推进，防止重置后版本回退复用（R7 P0-1）。
        let currentRaw = getRawSnapshotEpoch()
        guard epoch > currentRaw else { return }
        userDefaults.set(String(epoch), forKey: config.snapshotEpochKey)
    }

    func getRawNamespaceVersion() -> UInt64 {
        guard let str = userDefaults.string(forKey: config.namespaceVersionKey),
              let val = UInt64(str) else { return 0 }
        return val
    }

    func getNamespaceVersion() -> UInt64 {
        let rawVersion = getRawNamespaceVersion()
        let ledgerVersion = getEntitlementLedger()?.namespaceVersion ?? 0
        return max(rawVersion, ledgerVersion)
    }

    func setNamespaceVersion(_ version: UInt64) {
        // 直接比较原始键，确保原始键始终跟进最新版本号（R7 P0-1）。
        let currentRaw = getRawNamespaceVersion()
        guard version > currentRaw else { return }
        userDefaults.set(String(version), forKey: config.namespaceVersionKey)
    }

    func getKnownGraceDeadlines() -> [UInt64: GraceDeadlineRecord] {
        var result: [UInt64: GraceDeadlineRecord] = [:]
        if let raw = userDefaults.object(forKey: config.knownGraceDeadlinesKey) as? [String: [String: String]] {
            for (idStr, entry) in raw {
                guard let id = UInt64(idStr) else { continue }
                let observedAt = entry["graceObservedAt"]
                    .flatMap { Double($0) }
                    .flatMap { $0.isFinite && $0 > 0 ? Date(timeIntervalSince1970: $0) : nil }
                let graceEnd = entry["gracePeriodExpirationDate"]
                    .flatMap { Double($0) }
                    .flatMap { $0.isFinite && $0 > 0 ? Date(timeIntervalSince1970: $0) : nil }
                let verifiedSigned = entry["verifiedSignedDate"]
                    .flatMap { Double($0) }
                    .flatMap { $0.isFinite && $0 > 0 ? Date(timeIntervalSince1970: $0) : nil }
                result[id] = GraceDeadlineRecord(
                    graceObservedAt: observedAt,
                    gracePeriodExpirationDate: graceEnd,
                    verifiedSignedDate: verifiedSigned
                )
            }
        }
        if let ledgerDeadlines = getEntitlementLedger()?.knownGraceDeadlines {
            for (id, value) in ledgerDeadlines {
                result[id] = Self.mergeGraceDeadline(existing: result[id], incoming: value)
            }
        }
        return result
    }

    static func mergeGraceDeadline(
        existing: GraceDeadlineRecord?,
        incoming: GraceDeadlineRecord
    ) -> GraceDeadlineRecord {
        guard let existing else { return incoming }
        let earliestObserved: Date? = {
            switch (existing.graceObservedAt, incoming.graceObservedAt) {
            case (let a?, let b?): return min(a, b)
            case (let a?, nil): return a
            case (nil, let b?): return b
            case (nil, nil): return nil
            }
        }()
        // 按已验证签名版本合并宽限截止时间：旧证据或无版本证据绝不得覆盖更新的已验证截止时间；
        // 版本相同时取更保守（更早）的截止时间（R6 P1-4）。
        let resolvedEnd: Date?
        let resolvedSigned: Date?
        switch (existing.gracePeriodExpirationDate, incoming.gracePeriodExpirationDate) {
        case (nil, let incEnd?):
            resolvedEnd = incEnd
            resolvedSigned = incoming.verifiedSignedDate ?? existing.verifiedSignedDate
        case (let exEnd?, nil):
            resolvedEnd = exEnd
            resolvedSigned = existing.verifiedSignedDate ?? incoming.verifiedSignedDate
        case (nil, nil):
            resolvedEnd = nil
            resolvedSigned = [existing.verifiedSignedDate, incoming.verifiedSignedDate].compactMap { $0 }.max()
        case (let exEnd?, let incEnd?):
            switch (existing.verifiedSignedDate, incoming.verifiedSignedDate) {
            case (let exSig?, let incSig?):
                let diff = incSig.timeIntervalSince1970 - exSig.timeIntervalSince1970
                if diff > 1e-5 {
                    resolvedEnd = incEnd
                    resolvedSigned = incSig
                } else if diff < -1e-5 {
                    resolvedEnd = exEnd
                    resolvedSigned = exSig
                } else {
                    resolvedEnd = min(exEnd, incEnd)
                    resolvedSigned = exSig
                }
            case (nil, let incSig?):
                resolvedEnd = incEnd
                resolvedSigned = incSig
            case (let exSig?, nil):
                resolvedEnd = exEnd
                resolvedSigned = exSig
            case (nil, nil):
                resolvedEnd = min(exEnd, incEnd)
                resolvedSigned = nil
            }
        }
        return GraceDeadlineRecord(
            graceObservedAt: earliestObserved,
            gracePeriodExpirationDate: resolvedEnd,
            verifiedSignedDate: resolvedSigned
        )
    }

    func recordKnownGraceDeadlines(_ deadlines: [UInt64: GraceDeadlineRecord]) {
        guard !deadlines.isEmpty else { return }
        var merged = getKnownGraceDeadlines()
        for (id, value) in deadlines {
            merged[id] = Self.mergeGraceDeadline(existing: merged[id], incoming: value)
        }
        var encoded: [String: [String: String]] = [:]
        for (id, value) in merged {
            var entry: [String: String] = [:]
            if let obs = value.graceObservedAt, obs.timeIntervalSince1970.isFinite {
                entry["graceObservedAt"] = String(obs.timeIntervalSince1970)
            }
            if let end = value.gracePeriodExpirationDate, end.timeIntervalSince1970.isFinite {
                entry["gracePeriodExpirationDate"] = String(end.timeIntervalSince1970)
            }
            if let sig = value.verifiedSignedDate, sig.timeIntervalSince1970.isFinite {
                entry["verifiedSignedDate"] = String(sig.timeIntervalSince1970)
            }
            if !entry.isEmpty {
                encoded[String(id)] = entry
            }
        }
        if encoded.isEmpty {
            userDefaults.removeObject(forKey: config.knownGraceDeadlinesKey)
        } else {
            userDefaults.set(encoded, forKey: config.knownGraceDeadlinesKey)
        }
    }

    func getEntitlementLedger() -> EntitlementLedger? {
        guard let data = userDefaults.object(forKey: config.entitlementLedgerKey) as? Data else {
            return nil
        }
        return try? JSONDecoder().decode(EntitlementLedger.self, from: data)
    }

    func setEntitlementLedger(_ ledger: EntitlementLedger) {
        guard let data = try? JSONEncoder().encode(ledger) else { return }
        userDefaults.set(data, forKey: config.entitlementLedgerKey)
    }

    func getRawChainNegativeWatermarks() -> [String: ChainNegativeWatermark] {
        guard let data = userDefaults.object(forKey: config.chainNegativeWatermarksKey) as? Data,
              let decoded = try? JSONDecoder().decode([String: ChainNegativeWatermark].self, from: data) else {
            return [:]
        }
        return decoded
    }

    func getChainNegativeWatermarks() -> [String: ChainNegativeWatermark] {
        var result = getRawChainNegativeWatermarks()
        if let ledgerWms = getEntitlementLedger()?.chainNegativeWatermarks {
            for (key, incoming) in ledgerWms {
                result[key] = Self.newerChainNegativeWatermark(existing: result[key], incoming: incoming)
            }
        }
        return result
    }

    static func newerChainNegativeWatermark(
        existing: ChainNegativeWatermark?,
        incoming: ChainNegativeWatermark
    ) -> ChainNegativeWatermark {
        guard let existing else { return incoming }
        let eps: TimeInterval = 1e-5
        if let ep = existing.purchaseDate, let ip = incoming.purchaseDate,
           abs(ep.timeIntervalSince1970 - ip.timeIntervalSince1970) > eps {
            return ip > ep ? incoming : existing
        }
        if let ee = existing.expirationDate, let ie = incoming.expirationDate,
           abs(ee.timeIntervalSince1970 - ie.timeIntervalSince1970) > eps {
            return ie > ee ? incoming : existing
        }
        if let es = existing.signedDate, let isig = incoming.signedDate,
           abs(es.timeIntervalSince1970 - isig.timeIntervalSince1970) > eps {
            return isig > es ? incoming : existing
        }
        if incoming.kind.precedence > existing.kind.precedence {
            return incoming
        }
        return existing
    }

    func recordChainNegativeWatermarks(_ watermarks: [String: ChainNegativeWatermark]) {
        guard !watermarks.isEmpty else { return }
        var merged = getRawChainNegativeWatermarks()
        for (key, value) in watermarks {
            merged[key] = Self.newerChainNegativeWatermark(existing: merged[key], incoming: value)
        }
        guard let data = try? JSONEncoder().encode(merged) else { return }
        userDefaults.set(data, forKey: config.chainNegativeWatermarksKey)
    }

    func removeChainNegativeWatermarks(_ storageKeys: Set<String>) {
        guard !storageKeys.isEmpty else { return }
        var remaining = getRawChainNegativeWatermarks()
        for key in storageKeys { remaining.removeValue(forKey: key) }
        if remaining.isEmpty {
            userDefaults.removeObject(forKey: config.chainNegativeWatermarksKey)
        } else if let data = try? JSONEncoder().encode(remaining) {
            userDefaults.set(data, forKey: config.chainNegativeWatermarksKey)
        }
    }

    func getRawRevokedReversals() -> [UInt64: Date] {
        guard let raw = userDefaults.object(forKey: config.revokedReversalsKey) as? [String: String] else {
            return [:]
        }
        var result: [UInt64: Date] = [:]
        for (idStr, tsStr) in raw {
            guard let id = UInt64(idStr),
                  let ts = Double(tsStr),
                  ts.isFinite, ts > 0 else { continue }
            result[id] = Date(timeIntervalSince1970: ts)
        }
        return result
    }

    func getRevokedReversals() -> [UInt64: Date] {
        var result = getRawRevokedReversals()
        if let ledgerRev = getEntitlementLedger()?.revokedReversals {
            for (id, date) in ledgerRev {
                if let existing = result[id], existing.timeIntervalSince1970 >= date.timeIntervalSince1970 - 1e-5 {
                    continue
                }
                result[id] = date
            }
        }
        return result
    }

    func recordRevokedReversals(_ reversals: [UInt64: Date]) {
        guard !reversals.isEmpty else { return }
        var merged = getRawRevokedReversals()
        for (id, date) in reversals {
            if let existing = merged[id], existing.timeIntervalSince1970 >= date.timeIntervalSince1970 - 1e-5 {
                continue
            }
            merged[id] = date
        }
        var encoded: [String: String] = [:]
        for (id, date) in merged where date.timeIntervalSince1970.isFinite {
            encoded[String(id)] = String(date.timeIntervalSince1970)
        }
        userDefaults.set(encoded, forKey: config.revokedReversalsKey)
    }

    func removeRevokedReversals(_ ids: Set<UInt64>) {
        guard !ids.isEmpty else { return }
        var remaining = getRawRevokedReversals()
        for id in ids { remaining.removeValue(forKey: id) }
        if remaining.isEmpty {
            userDefaults.removeObject(forKey: config.revokedReversalsKey)
        } else {
            var encoded: [String: String] = [:]
            for (id, date) in remaining where date.timeIntervalSince1970.isFinite {
                encoded[String(id)] = String(date.timeIntervalSince1970)
            }
            userDefaults.set(encoded, forKey: config.revokedReversalsKey)
        }
    }

    func getRawUpgradedTransactionIDs() -> Set<UInt64> {
        let strings = userDefaults.stringArray(forKey: config.upgradedTransactionIDsKey) ?? []
        return Set(strings.compactMap { UInt64($0) })
    }

    func getUpgradedTransactionIDs() -> Set<UInt64> {
        var result = getRawUpgradedTransactionIDs()
        if let ledgerUpgraded = getEntitlementLedger()?.upgradedTransactionIDs {
            result.formUnion(ledgerUpgraded)
        }
        return result
    }

    func recordUpgradedTransactionIDs(_ ids: Set<UInt64>) {
        guard !ids.isEmpty else { return }
        let merged = getRawUpgradedTransactionIDs().union(ids)
        userDefaults.set(merged.map { String($0) }.sorted(), forKey: config.upgradedTransactionIDsKey)
    }

    func getRawResetGeneration() -> UInt64 {
        guard let str = userDefaults.string(forKey: config.resetGenerationKey),
              let val = UInt64(str) else { return 0 }
        return val
    }

    func getResetGeneration() -> UInt64 {
        let rawGen = getRawResetGeneration()
        let ledgerGen = getEntitlementLedger()?.resetGeneration ?? 0
        return max(rawGen, ledgerGen)
    }

    func setResetGeneration(_ generation: UInt64) {
        let currentRaw = getRawResetGeneration()
        guard generation > currentRaw else { return }
        userDefaults.set(String(generation), forKey: config.resetGenerationKey)
    }

    @discardableResult
    func advanceEpochsForReset() -> (snapshotEpoch: UInt64, namespaceVersion: UInt64) {
        // 先在账本尚存时读取最大值与可持久负证据，推进原始版本键与显式重置代次并写入权威空重置账本，
        // 避免重置期间单个旧键删除失败导致冷启动重新播种买断，同时与普通提交失败严格区分（R11 P0-5 / R10 P0-4 / R8 P0-4）。
        let nextEpoch = getSnapshotEpoch() + 1
        let nextVersion = getNamespaceVersion() + 1
        let nextResetGen = getResetGeneration() + 1
        let preservedRevokedMeta = getRevokedTransactionMeta()
        let preservedWatermarks = getChainNegativeWatermarks()
        let preservedReversals = getRevokedReversals()
        let preservedUpgraded = Array(getUpgradedTransactionIDs()).sorted()
        setSnapshotEpoch(nextEpoch)
        setNamespaceVersion(nextVersion)
        setResetGeneration(nextResetGen)
        NamespaceResetRegistry.shared.bump(for: config.namespace)
        userDefaults.removeObject(forKey: config.activeTransactionVersionsKey)
        userDefaults.removeObject(forKey: config.knownGraceDeadlinesKey)
        let resetLedger = EntitlementLedger(
            namespaceVersion: nextVersion,
            snapshotEpoch: nextEpoch,
            purchases: [],
            hasExplicitLifetimeDecision: true,
            hasLifetime: false,
            sources: [:],
            revokedMeta: preservedRevokedMeta,
            knownGraceDeadlines: [:],
            lastSubscriptionValidationTime: nil,
            chainNegativeWatermarks: preservedWatermarks,
            revokedReversals: preservedReversals,
            upgradedTransactionIDs: preservedUpgraded,
            resetGeneration: nextResetGen
        )
        setEntitlementLedger(resetLedger)
        if getEntitlementLedger() != resetLedger {
            userDefaults.removeObject(forKey: config.entitlementLedgerKey)
        }
        return (getRawSnapshotEpoch(), getRawNamespaceVersion())
    }

    /// 仅读取旧 `activeTransactionVersionsKey` 原始分键，供写入回读校验或无账本旧缓存迁移使用（R6 P0-3）。
    func getRawActiveSourceVersions() -> [String: PersistedSourceVersion] {
        guard let raw = userDefaults.object(forKey: config.activeTransactionVersionsKey) as? [String: [String: String]] else {
            return [:]
        }
        var result: [String: PersistedSourceVersion] = [:]
        for (key, entry) in raw {
            let productID = entry["productID"] ?? key
            let ownershipKind = entry["ownershipKind"].flatMap { Int($0) } ?? 0
            let chainID = entry["chainID"].flatMap { UInt64($0) }
            let id = entry["id"].flatMap { UInt64($0) }
            let purchaseDate = entry["purchaseDate"]
                .flatMap { Double($0) }
                .flatMap { $0.isFinite && $0 > 0 ? Date(timeIntervalSince1970: $0) : nil }
            let expirationDate = entry["expirationDate"]
                .flatMap { Double($0) }
                .flatMap { $0.isFinite && $0 > 0 ? Date(timeIntervalSince1970: $0) : nil }
            let signedDate = entry["signedDate"]
                .flatMap { Double($0) }
                .flatMap { $0.isFinite && $0 > 0 ? Date(timeIntervalSince1970: $0) : nil }
            let graceObservedAt = entry["graceObservedAt"]
                .flatMap { Double($0) }
                .flatMap { $0.isFinite && $0 > 0 ? Date(timeIntervalSince1970: $0) : nil }
            let gracePeriodExpirationDate = entry["gracePeriodExpirationDate"]
                .flatMap { Double($0) }
                .flatMap { $0.isFinite && $0 > 0 ? Date(timeIntervalSince1970: $0) : nil }
            let graceVerifiedSignedDate = entry["graceVerifiedSignedDate"]
                .flatMap { Double($0) }
                .flatMap { $0.isFinite && $0 > 0 ? Date(timeIntervalSince1970: $0) : nil }
            let lastVerifiedAt = entry["lastVerifiedAt"]
                .flatMap { Double($0) }
                .flatMap { $0.isFinite && $0 > 0 ? Date(timeIntervalSince1970: $0) : nil }
            let version = PersistedSourceVersion(
                productID: productID,
                ownershipKind: ownershipKind,
                chainID: chainID,
                id: id,
                purchaseDate: purchaseDate,
                expirationDate: expirationDate,
                signedDate: signedDate,
                graceObservedAt: graceObservedAt,
                gracePeriodExpirationDate: gracePeriodExpirationDate,
                graceVerifiedSignedDate: graceVerifiedSignedDate,
                lastVerifiedAt: lastVerifiedAt
            )
            result[version.storageKey] = version
        }
        return result
    }

    /// 权威来源恢复：当原子账本 `EntitlementLedger` 存在时，对账本与原始来源分键取对称 fail-closed 交集：
    /// 无论完整快照期间是 `activeTransactionVersionsKey` 失败（R6 P0-3）还是 `entitlementLedgerKey` 失败（R7 P0-2），
    /// 已被排除的旧来源均无法从另一键回流；无账本时回退读取旧分键以兼容 0.4.1 升级。
    func getActiveSourceVersions() -> [String: PersistedSourceVersion] {
        guard let ledger = getEntitlementLedger() else {
            return getRawActiveSourceVersions()
        }
        let rawSources = getRawActiveSourceVersions()
        let sharedKeys = Set(ledger.sources.keys).intersection(Set(rawSources.keys))
        var resolved: [String: PersistedSourceVersion] = [:]
        for key in sharedKeys {
            guard let l = ledger.sources[key], let r = rawSources[key] else { continue }
            resolved[key] = Self.newerPersistedSourceVersion(l, r)
        }
        return resolved
    }

    private static func newerPersistedSourceVersion(
        _ lhs: PersistedSourceVersion,
        _ rhs: PersistedSourceVersion
    ) -> PersistedSourceVersion {
        let eps: TimeInterval = 1e-5
        if let lp = lhs.purchaseDate, let rp = rhs.purchaseDate,
           abs(lp.timeIntervalSince1970 - rp.timeIntervalSince1970) > eps {
            return lp > rp ? lhs : rhs
        }
        if let le = lhs.expirationDate, let re = rhs.expirationDate,
           abs(le.timeIntervalSince1970 - re.timeIntervalSince1970) > eps {
            return le > re ? lhs : rhs
        }
        if let ls = lhs.signedDate, let rs = rhs.signedDate,
           abs(ls.timeIntervalSince1970 - rs.timeIntervalSince1970) > eps {
            return ls > rs ? lhs : rhs
        }
        // 同交易版本合并宽限截止时间，保证更高续订签名版本胜出（R8 P0-7）。
        let mergedGrace = mergeGraceDeadline(
            existing: GraceDeadlineRecord(
                graceObservedAt: lhs.graceObservedAt,
                gracePeriodExpirationDate: lhs.gracePeriodExpirationDate,
                verifiedSignedDate: lhs.graceVerifiedSignedDate
            ),
            incoming: GraceDeadlineRecord(
                graceObservedAt: rhs.graceObservedAt,
                gracePeriodExpirationDate: rhs.gracePeriodExpirationDate,
                verifiedSignedDate: rhs.graceVerifiedSignedDate
            )
        )
        // 对称 fail-closed：仅当账本与原始来源均存在确认验证时间时才保留较早者，防止未提交原始键绕过账本回滚（R11 P1-4 / R8 P0-6）。
        let mergedVerifiedAt: Date? = {
            if let l = lhs.lastVerifiedAt, let r = rhs.lastVerifiedAt {
                return min(l, r)
            }
            return nil
        }()
        return PersistedSourceVersion(
            productID: lhs.productID,
            ownershipKind: lhs.ownershipKind,
            chainID: lhs.chainID ?? rhs.chainID,
            id: lhs.id ?? rhs.id,
            purchaseDate: lhs.purchaseDate ?? rhs.purchaseDate,
            expirationDate: lhs.expirationDate ?? rhs.expirationDate,
            signedDate: lhs.signedDate ?? rhs.signedDate,
            graceObservedAt: mergedGrace.graceObservedAt,
            gracePeriodExpirationDate: mergedGrace.gracePeriodExpirationDate,
            graceVerifiedSignedDate: mergedGrace.verifiedSignedDate,
            lastVerifiedAt: mergedVerifiedAt
        )
    }

    func setActiveSourceVersions(_ versions: [String: PersistedSourceVersion]) {
        if versions.isEmpty {
            userDefaults.removeObject(forKey: config.activeTransactionVersionsKey)
            return
        }
        var encoded: [String: [String: String]] = [:]
        for (key, value) in versions {
            var entry: [String: String] = [
                "productID": value.productID,
                "ownershipKind": String(value.ownershipKind)
            ]
            if let chainID = value.chainID { entry["chainID"] = String(chainID) }
            if let id = value.id { entry["id"] = String(id) }
            if let purchaseDate = value.purchaseDate, purchaseDate.timeIntervalSince1970.isFinite {
                entry["purchaseDate"] = String(purchaseDate.timeIntervalSince1970)
            }
            if let expirationDate = value.expirationDate, expirationDate.timeIntervalSince1970.isFinite {
                entry["expirationDate"] = String(expirationDate.timeIntervalSince1970)
            }
            if let signedDate = value.signedDate, signedDate.timeIntervalSince1970.isFinite {
                entry["signedDate"] = String(signedDate.timeIntervalSince1970)
            }
            if let graceObservedAt = value.graceObservedAt, graceObservedAt.timeIntervalSince1970.isFinite {
                entry["graceObservedAt"] = String(graceObservedAt.timeIntervalSince1970)
            }
            if let graceEnd = value.gracePeriodExpirationDate, graceEnd.timeIntervalSince1970.isFinite {
                entry["gracePeriodExpirationDate"] = String(graceEnd.timeIntervalSince1970)
            }
            if let graceSigned = value.graceVerifiedSignedDate, graceSigned.timeIntervalSince1970.isFinite {
                entry["graceVerifiedSignedDate"] = String(graceSigned.timeIntervalSince1970)
            }
            if let lastVerified = value.lastVerifiedAt, lastVerified.timeIntervalSince1970.isFinite {
                entry["lastVerifiedAt"] = String(lastVerified.timeIntervalSince1970)
            }
            encoded[key] = entry
        }
        userDefaults.set(encoded, forKey: config.activeTransactionVersionsKey)
    }

    /// 兼容查询：返回每个 productID 的最新版本（优先最新 purchaseDate）。
    func getActiveTransactionVersions() -> [String: (id: UInt64?, purchaseDate: Date?)] {
        var result: [String: (id: UInt64?, purchaseDate: Date?)] = [:]
        for version in getActiveSourceVersions().values {
            if let existing = result[version.productID] {
                if let vp = version.purchaseDate, let ep = existing.purchaseDate, vp > ep {
                    result[version.productID] = (version.id, version.purchaseDate)
                }
            } else {
                result[version.productID] = (version.id, version.purchaseDate)
            }
        }
        return result
    }

    // MARK: - Cache Management

    public func clearAllCache() {
        // 直接清理缓存时单调推进原始 epoch、namespaceVersion 与显式重置代次，递增进程重置代数并写入权威空重置账本，
        // 避免单键删除失败后冷启动误按旧格式重新播种买断，并与普通提交失败严格区分（R11 P0-5 / R10 P0-4 / R8 P0-4）。
        let nextEpoch = getSnapshotEpoch() + 1
        let nextVersion = getNamespaceVersion() + 1
        let nextResetGen = getResetGeneration() + 1
        let preservedRevokedMeta = getRevokedTransactionMeta()
        let preservedWatermarks = getChainNegativeWatermarks()
        let preservedReversals = getRevokedReversals()
        let preservedUpgraded = Array(getUpgradedTransactionIDs()).sorted()
        setSnapshotEpoch(nextEpoch)
        setNamespaceVersion(nextVersion)
        setResetGeneration(nextResetGen)
        NamespaceResetRegistry.shared.bump(for: config.namespace)
        let keys = [
            config.lastValidPurchasesKey,
            config.lastValidationKey,
            config.cachedUserStatusKey,
            config.lastLoginRejectionKey,
            config.lastForegroundCheckKey,
            config.offlineGracePeriodKey,
            config.subscriptionHistoryKey,
            config.lifetimeEntitlementKey,
            config.activeTransactionVersionsKey,
            config.knownGraceDeadlinesKey
        ]

        for key in keys {
            userDefaults.removeObject(forKey: key)
        }
        let resetLedger = EntitlementLedger(
            namespaceVersion: nextVersion,
            snapshotEpoch: nextEpoch,
            purchases: [],
            hasExplicitLifetimeDecision: true,
            hasLifetime: false,
            sources: [:],
            revokedMeta: preservedRevokedMeta,
            knownGraceDeadlines: [:],
            lastSubscriptionValidationTime: nil,
            chainNegativeWatermarks: preservedWatermarks,
            revokedReversals: preservedReversals,
            upgradedTransactionIDs: preservedUpgraded,
            resetGeneration: nextResetGen
        )
        setEntitlementLedger(resetLedger)
        if getEntitlementLedger() != resetLedger {
            userDefaults.removeObject(forKey: config.entitlementLedgerKey)
        }
        if getLastValidationTime() == nil {
            NamespaceMonotonicClockStore.shared.resetAll(for: config.lastValidationKey)
        }

        logCacheOperation("Cleared all cache")
    }

    /// 清理可挥发的访问证据（当前权益 ID、验证时间、缓存状态、登录/前台检查时间），
    /// 但**保留**可持久的订阅历史、终身买断证据与撤销记录。
    public func clearVolatileCache() {
        let keys = [
            config.lastValidPurchasesKey,
            config.lastValidationKey,
            config.cachedUserStatusKey,
            config.lastLoginRejectionKey,
            config.lastForegroundCheckKey,
            config.offlineGracePeriodKey
        ]

        for key in keys {
            userDefaults.removeObject(forKey: key)
        }
        if getLastValidationTime() == nil {
            NamespaceMonotonicClockStore.shared.resetTransientCaps(for: config.lastValidationKey)
        }

        logCacheOperation("Cleared volatile cache (preserved subscription history and lifetime)")
    }
    
    // MARK: - Offline Protection
    
    public func getOfflineProtectionStatus(maxGracePeriod: TimeInterval) -> (isProtected: Bool, remainingTime: TimeInterval?) {
        guard let lastValidation = getLastValidationTime() else {
            return (false, nil)
        }
        guard maxGracePeriod.isFinite, maxGracePeriod > 0 else {
            return (false, nil)
        }

        let validationEpoch = lastValidation.timeIntervalSince1970
        let timeSinceLastValidation = Date().timeIntervalSince(lastValidation)
        // 时钟回拨（上次验证时间晚于当前时间）必须 fail closed，避免授予超期离线宽限。
        guard timeSinceLastValidation >= 0 else {
            return (false, nil)
        }
        let wallRemaining = maxGracePeriod - timeSinceLastValidation
        return NamespaceMonotonicClockStore.shared.evaluate(
            key: config.lastValidationKey,
            validationEpoch: validationEpoch,
            wallRemaining: wallRemaining
        )
    }
    
    // MARK: - Status Inference (catalog-agnostic)
    
    public func inferUserStatusFromPurchases() -> UserSubscriptionStatus {
        let purchases = getLastValidPurchases()
        return purchases.isEmpty ? .newUser : .activeSubscriber
    }
    
    // MARK: - Validation Helpers
    
    public func shouldValidateOnStartup() -> Bool {
        // 检查是否有购买记录需要验证
        let purchases = getLastValidPurchases()
        guard !purchases.isEmpty else { return false }

        guard let lastValidation = getLastValidationTime() else {
            return true // 有购买但从未验证过，需要验证
        }

        let elapsed = Date().timeIntervalSince(lastValidation)
        if elapsed < 0 { return true }
        return elapsed > config.startupValidationInterval
    }

    public func shouldCheckOnForeground() -> Bool {
        guard let lastCheck = getLastForegroundCheckTime() else {
            return true // 从未检查过
        }
        let elapsed = Date().timeIntervalSince(lastCheck)
        if elapsed < 0 { return true }
        return elapsed >= config.foregroundCheckInterval
    }
    
    // MARK: - Logging helper
    private func logCacheOperation(_ message: String) {
        #if DEBUG
        print("[PurchaseCache] \(message)")
        #endif
    }
}
