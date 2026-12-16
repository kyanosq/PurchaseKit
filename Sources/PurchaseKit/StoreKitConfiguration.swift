import Foundation

// MARK: - StoreKit Configuration

public struct StoreKitConfiguration: Sendable {
    // MARK: - Offline Protection Settings

    /// 配置命名空间（供内部耐久层派生隔离键）
    let namespace: String

    /// 离线宽限期（7天）
    public let maxOfflineGracePeriod: TimeInterval

    /// 上次成功验证的缓存键
    public let lastValidationKey: String

    /// 上次有效购买的缓存键
    public let lastValidPurchasesKey: String

    /// 离线宽限期的缓存键
    public let offlineGracePeriodKey: String

    /// 缓存用户状态的键
    public let cachedUserStatusKey: String

    /// 订阅历史证据键（与“当前权益 ID”分离，仅累加、不在权益过期时抹除）
    public let subscriptionHistoryKey: String

    /// 终身买断权益键（非过期权益的持久标记）
    public let lifetimeEntitlementKey: String

    /// 已验证撤销交易 ID 持久化键（防止重启后重放旧正载荷或迟到旧退款误删新复购）
    let revokedTransactionIDsKey: String

    /// 已验证撤销交易元数据键（含 productID / signedDate，支持旧版缓存升级半写入恢复与防迟到完整快照解除墓碑）
    let revokedTransactionMetaKey: String

    /// 最近一次已验证活跃交易元数据键（重启后仍可对比旧交易版本）
    let activeTransactionVersionsKey: String

    /// 命名空间级完整权威快照版本号键（跨同命名空间 manager 收敛已排除来源，R5 P0-1）
    let snapshotEpochKey: String

    /// 命名空间级单调变更版本号键（涵盖完整快照、增量交付与重置，永不归零，R6 P0-1 / P0-2）
    let namespaceVersionKey: String

    /// 已观察/已验证的账单宽限截止时间键（含已过期截止时间，防止后续完整快照重新激活过期宽限，R5 P1-5）
    let knownGraceDeadlinesKey: String

    /// 单键原子权益账本（将完整快照版本、购买集合、终身决定、活跃来源、撤销元数据与宽限截止时间单键原子落盘，R5 P0-2 / P0-3）
    let entitlementLedgerKey: String

    /// 按交易链保存的最新已确认负版本水位线键（防止旧正交易在同链更新退款/升级后重放复活，R8 P0-2）
    let chainNegativeWatermarksKey: String

    /// 已被更新完整正快照合法解除的撤销交易 ID 及解除签名时间键（跨实例同步解除旧墓碑，R8 P1-1）
    let revokedReversalsKey: String

    /// 已被升级淘汰的交易 ID 独立持久键（不随同链退款解除而抹除，R11 P0-2）
    let upgradedTransactionIDsKey: String

    /// 显式完整重置代次键（仅由 clearAllCache / advanceEpochsForReset 单调递增，避免普通提交版本滞后被误判为重置，R11 P0-5）
    let resetGenerationKey: String

    /// 旧键一次性迁移完成标记键（防止 clearAllCache 后再次导入旧键）
    let legacyMigrationCompletedKey: String

    /// 已逐键处理过的旧键集合（即便某一旧键迁移写入失败，已处理旧键在清理后也不会回流）
    let migratedLegacyKeysKey: String

    // MARK: - Login Protection Settings

    /// 登录冷却期（30分钟）- 用户拒绝登录后的等待时间
    public let loginCooldownPeriod: TimeInterval

    /// 上次拒绝登录的缓存键
    public let lastLoginRejectionKey: String

    // MARK: - Foreground Check Settings

    /// 前台检查间隔（3小时）- 应用进入前台时检查订阅状态的频率
    public let foregroundCheckInterval: TimeInterval

    /// 上次前台检查的缓存键
    public let lastForegroundCheckKey: String

    // MARK: - Validation Settings

    /// 启动时验证间隔（7天）- 应用启动时进行订阅验证的频率
    public let startupValidationInterval: TimeInterval

    /// 退款检查延迟时间（10分钟）- 应用启动后延迟检查退款的时间
    public let refundCheckDelay: TimeInterval

    /// 前台退款检查间隔（6小时）- 前台检查退款的最小间隔
    public let foregroundRefundCheckInterval: TimeInterval

    // MARK: - Cache Settings

    /// Pro访问状态缓存间隔（30秒）
    public let proAccessCacheInterval: TimeInterval

    /// StoreKit初始化延迟（2秒）- 避免启动时立即弹出登录框
    public let storeKitInitDelay: TimeInterval

    // MARK: - Public Initializer

    /// 以宿主命名空间构造配置；所有持久化键由该命名空间派生。
    ///
    /// - Parameters:
    ///   - namespace: 非空命名空间，例如 `<bundleIdentifier>.PurchaseKit`。
    ///     持久化键形如 `<namespace>.lastSuccessfulValidation`。
    ///   - 其余参数为时间策略，缺省值与生产配置一致。
    public init(
        namespace: String,
        maxOfflineGracePeriod: TimeInterval = 7 * 24 * 60 * 60,
        loginCooldownPeriod: TimeInterval = 30 * 60,
        foregroundCheckInterval: TimeInterval = 3 * 60 * 60,
        startupValidationInterval: TimeInterval = 7 * 24 * 60 * 60,
        refundCheckDelay: TimeInterval = 10 * 60,
        foregroundRefundCheckInterval: TimeInterval = 6 * 60 * 60,
        proAccessCacheInterval: TimeInterval = 30,
        storeKitInitDelay: TimeInterval = 2
    ) {
        let namespace = namespace.trimmingCharacters(in: .whitespacesAndNewlines)
        precondition(!namespace.isEmpty, "StoreKitConfiguration namespace must not be empty")
        self.namespace = namespace
        self.maxOfflineGracePeriod = Self.sanitizeNonNegative(maxOfflineGracePeriod)
        self.lastValidationKey = namespace + ".lastSuccessfulValidation"
        self.lastValidPurchasesKey = namespace + ".lastValidPurchases"
        self.offlineGracePeriodKey = namespace + ".offlineGracePeriod"
        self.cachedUserStatusKey = namespace + ".cachedUserStatus"
        self.subscriptionHistoryKey = namespace + ".subscriptionHistory"
        self.lifetimeEntitlementKey = namespace + ".lifetimeEntitlement"
        self.revokedTransactionIDsKey = namespace + ".revokedTransactionIDs"
        self.revokedTransactionMetaKey = namespace + ".revokedTransactionMeta"
        self.activeTransactionVersionsKey = namespace + ".activeTransactionVersions"
        self.snapshotEpochKey = namespace + ".snapshotEpoch"
        self.namespaceVersionKey = namespace + ".namespaceVersion"
        self.knownGraceDeadlinesKey = namespace + ".knownGraceDeadlines"
        self.entitlementLedgerKey = namespace + ".entitlementLedger"
        self.chainNegativeWatermarksKey = namespace + ".chainNegativeWatermarks"
        self.revokedReversalsKey = namespace + ".revokedReversals"
        self.upgradedTransactionIDsKey = namespace + ".upgradedTransactionIDs"
        self.resetGenerationKey = namespace + ".resetGeneration"
        self.legacyMigrationCompletedKey = namespace + ".legacyMigrationCompleted"
        self.migratedLegacyKeysKey = namespace + ".migratedLegacyKeys"
        self.loginCooldownPeriod = Self.sanitizeNonNegative(loginCooldownPeriod)
        self.lastLoginRejectionKey = namespace + ".lastLoginRejection"
        self.foregroundCheckInterval = Self.sanitizeNonNegative(foregroundCheckInterval)
        self.lastForegroundCheckKey = namespace + ".lastForegroundCheck"
        self.startupValidationInterval = Self.sanitizeNonNegative(startupValidationInterval)
        self.refundCheckDelay = Self.sanitizeNonNegative(refundCheckDelay)
        self.foregroundRefundCheckInterval = Self.sanitizeNonNegative(foregroundRefundCheckInterval)
        self.proAccessCacheInterval = Self.sanitizeNonNegative(proAccessCacheInterval)
        self.storeKitInitDelay = Self.sanitizeNonNegative(storeKitInitDelay)
    }

    private static func sanitizeNonNegative(_ value: TimeInterval) -> TimeInterval {
        value.isFinite && value > 0 ? value : 0
    }

    // MARK: - Namespace Resolution

    /// 宿主 bundle identifier；缺失时退回到包名 `PurchaseKit`。
    private static var hostBundleNamespace: String {
        Bundle.main.bundleIdentifier ?? "PurchaseKit"
    }

    // MARK: - Default Configuration

    /// 生产配置：使用宿主 bundle identifier 加 `.PurchaseKit` 作为命名空间。
    public static let `default` = StoreKitConfiguration(
        namespace: hostBundleNamespace + ".PurchaseKit"
    )

    // MARK: - Debug Configuration

    public static let debug = StoreKitConfiguration(
        namespace: hostBundleNamespace + ".PurchaseKit.debug",
        maxOfflineGracePeriod: 1 * 60 * 60, // 1小时（便于测试）
        loginCooldownPeriod: 5 * 60, // 5分钟（便于测试）
        foregroundCheckInterval: 30 * 60, // 30分钟（更频繁的检查）
        startupValidationInterval: 1 * 60 * 60, // 1小时
        refundCheckDelay: 30, // 30秒
        foregroundRefundCheckInterval: 1 * 60 * 60, // 1小时
        proAccessCacheInterval: 5, // 5秒
        storeKitInitDelay: 0.5 // 0.5秒
    )

    // MARK: - Staging Configuration

    public static let staging = StoreKitConfiguration(
        namespace: hostBundleNamespace + ".PurchaseKit.staging",
        maxOfflineGracePeriod: 3 * 24 * 60 * 60, // 3天
        loginCooldownPeriod: 15 * 60, // 15分钟
        foregroundCheckInterval: 2 * 60 * 60, // 2小时
        startupValidationInterval: 3 * 24 * 60 * 60, // 3天
        refundCheckDelay: 5 * 60, // 5分钟
        foregroundRefundCheckInterval: 3 * 60 * 60, // 3小时
        proAccessCacheInterval: 15, // 15秒
        storeKitInitDelay: 1.0 // 1秒
    )

    // MARK: - Environment Detection

    public static var current: StoreKitConfiguration {
        #if DEBUG
        return .debug
        #elseif STAGING
        return .staging
        #else
        return .default
        #endif
    }
}

// MARK: - Configuration Extensions

public extension StoreKitConfiguration {
    /// 检查配置是否为调试模式
    var isDebugMode: Bool {
        return storeKitInitDelay < 1.0
    }

    /// 获取配置环境名称
    var environmentName: String {
        if isDebugMode {
            return "Debug"
        } else if maxOfflineGracePeriod < 7 * 24 * 60 * 60 {
            return "Staging"
        } else {
            return "Production"
        }
    }
}
