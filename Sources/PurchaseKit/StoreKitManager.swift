import Foundation
import StoreKit
import os
import Observation
#if canImport(UIKit)
import UIKit
#endif

/// 发行版里也会执行的日志走统一日志系统，不走 stdout。与 `UserDefaultsProtocol` 一致：
/// 可能暴露用户购买内容的字段按 `.private` 打点，不在设备日志里留下明文商品 ID。
/// （`PurchaseCache` 的调试日志本就用 `#if DEBUG` 包住，这里补的是发行版也会跑的那些。）
private let storeLog = Logger(subsystem: "PurchaseKit", category: "Store")

// MARK: - Notification Names

public extension Notification.Name {
    static let purchaseRefunded = Notification.Name("purchaseRefunded")
    static let purchaseValidationFailed = Notification.Name("purchaseValidationFailed")
}

@available(iOS 17.0, macOS 14.0, watchOS 10.0, tvOS 17.0, *)
public struct PromotionalOfferSignature: Sendable {
    public let offerID: String
    public let keyIdentifier: String
    public let nonce: UUID
    public let signature: Data
    public let timestamp: Int

    public init(offerID: String, keyIdentifier: String, nonce: UUID, signature: Data, timestamp: Int) {
        self.offerID = offerID
        self.keyIdentifier = keyIdentifier
        self.nonce = nonce
        self.signature = signature
        self.timestamp = timestamp
    }
}

@available(iOS 17.0, macOS 14.0, watchOS 10.0, tvOS 17.0, *)
public protocol PromotionalOfferSigning {
    func signingInfo(for product: Product, offer: Product.SubscriptionOffer) async throws -> PromotionalOfferSignature
}

/// 进程级按签名器实例身份串行化的调度注册表：
/// 即使多个 `StoreKitManager` 共享同一个非线程安全 `PromotionalOfferSigning` 实例，
/// 所有 `signingInfo` 调用也会严格串行执行，且全部等待者完成后自动清理队列条目（R4 P2-3）。
@available(iOS 17.0, macOS 14.0, watchOS 10.0, tvOS 17.0, *)
private final class SignerSerializationRegistry: @unchecked Sendable {
    static let shared = SignerSerializationRegistry()

    enum Key: Hashable, Sendable {
        case object(ObjectIdentifier)
        case valueType(ObjectIdentifier)
    }

    private final class QueuedEntry: @unchecked Sendable {
        let id = UUID()
        var cancelled = false
        var startContinuation: CheckedContinuation<Bool, Never>?
    }

    private struct SlotState {
        var running: QueuedEntry?
        var waiting: [QueuedEntry] = []
    }

    private let lock = NSLock()
    private var slots: [Key: SlotState] = [:]
    private var _testOnQueuedHook: (@Sendable () -> Void)?

    func setTestOnQueuedHook(_ hook: (@Sendable () -> Void)?) {
        lock.withLock { _testOnQueuedHook = hook }
    }

    static func key(for signer: any PromotionalOfferSigning) -> Key {
        if type(of: signer) is AnyClass {
            return .object(ObjectIdentifier(signer as AnyObject))
        }
        return .valueType(ObjectIdentifier(type(of: signer)))
    }

    func enqueue<T: Sendable>(
        forKey k: Key,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try Task.checkCancellation()
        let entry = QueuedEntry()

        // 1) 将排队等待取消与实际签名执行串行槽位解耦：排队期间取消立即脱离队列并抛出 CancellationError，
        // 绝不阻塞等待前序请求完成，同时严格保证同一签名器同一时刻最多仅有一个操作在执行（R10 P1-8）。
        let acquired: Bool = await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                let (immediate, queuedHook): (Bool?, (@Sendable () -> Void)?) = lock.withLock {
                    if entry.cancelled || Task.isCancelled {
                        entry.cancelled = true
                        return (false, nil)
                    }
                    var state = slots[k] ?? SlotState()
                    if state.running == nil {
                        state.running = entry
                        slots[k] = state
                        return (true, nil)
                    } else {
                        entry.startContinuation = cont
                        state.waiting.append(entry)
                        slots[k] = state
                        return (nil, _testOnQueuedHook)
                    }
                }
                if let immediate {
                    cont.resume(returning: immediate)
                } else {
                    queuedHook?()
                }
            }
        } onCancel: {
            let contToCancel: CheckedContinuation<Bool, Never>? = lock.withLock {
                entry.cancelled = true
                if let cont = entry.startContinuation {
                    entry.startContinuation = nil
                    if var state = slots[k] {
                        state.waiting.removeAll { $0.id == entry.id }
                        if state.running == nil && state.waiting.isEmpty {
                            slots.removeValue(forKey: k)
                        } else {
                            slots[k] = state
                        }
                    }
                    return cont
                }
                return nil
            }
            contToCancel?.resume(returning: false)
        }

        guard acquired else {
            throw CancellationError()
        }

        defer {
            releaseSlot(forKey: k, entryID: entry.id)
        }

        try Task.checkCancellation()
        return try await operation()
    }

    private func releaseSlot(forKey k: Key, entryID: UUID) {
        let nextCont: CheckedContinuation<Bool, Never>? = lock.withLock {
            guard var state = slots[k], state.running?.id == entryID else { return nil }
            state.running = nil
            while !state.waiting.isEmpty {
                let next = state.waiting.removeFirst()
                if next.cancelled {
                    continue
                }
                state.running = next
                let cont = next.startContinuation
                next.startContinuation = nil
                slots[k] = state
                return cont
            }
            slots.removeValue(forKey: k)
            return nil
        }
        nextCont?.resume(returning: true)
    }
}

@available(iOS 17.0, macOS 14.0, watchOS 10.0, tvOS 17.0, *)
@MainActor
@Observable
public final class StoreKitManager {

    // MARK: - Catalog
    private let catalog: PurchaseCatalog

    // MARK: - Published Properties

    public private(set) var userStatus: UserSubscriptionStatus = .newUser
    public private(set) var availableSubscriptions: [SubscriptionType] = []
    public private(set) var availableLifetimePurchases: [LifetimePurchase] = []
    public private(set) var currentOffer: OfferType = .none
    public private(set) var products: [Product] = []
    public private(set) var purchasedProductIDs: Set<String> = []
    /// 仅在内存中记录经签名验证、金额明确为零的有效终身买断商品 ID；绝不从缓存或商品列表推断。
    public private(set) var zeroPriceLifetimeProductIDs: Set<String> = []
    /// 本进程内至少已完成并提交过一次完整的 `Transaction.currentEntitlements` 已验证快照。
    public private(set) var hasVerifiedCurrentEntitlements = false
    /// 本进程内已提交过一次已验证的撤销/退款交易（在完整快照提交无撤销后复位）。
    public private(set) var hasVerifiedRevocation = false
    public private(set) var subscriptionGroupStatus: RenewalState = .expired
    public private(set) var activeTransaction: Transaction?
    public private(set) var eligiblePromotionalOffers: [Product.SubscriptionOffer] = []
    /// 当前用户符合资格的 App Store Win-Back 优惠 ID，来自已验证的续订信息（iOS 18 起；更早系统恒为空）。
    public private(set) var eligibleWinBackOfferIDs: [String] = []
    public private(set) var eligibleIntroductoryOfferProductIDs: Set<String> = []

    // MARK: - Private Lifecycle & Concurrency State

    /// 线程安全的后台任务与观察者容器：使 `nonisolated deinit` 可无警告同步取消所有后台任务与观察者。
    private final class TaskLifecycleHolder: @unchecked Sendable {
        private let lock = NSLock()
        private var initTask: Task<Void, Never>?
        private var updateListenerTask: Task<Void, Never>?
        private var subscriptionStatusTask: Task<Void, Never>?
        private var refundCheckTask: Task<Void, Never>?
        private var postDeliveryRefreshTask: Task<Void, Never>?
        private var productsLoadCancel: (@Sendable () -> Void)?
        private var activeEntitlementRefresh: SharedEntitlementRefresh?
        private var foregroundObserver: NSObjectProtocol?

        func setInitTask(_ task: Task<Void, Never>?) {
            let previous = lock.withLock { () -> Task<Void, Never>? in
                let old = initTask; initTask = task; return old
            }
            previous?.cancel()
        }

        func setUpdateListenerTask(_ task: Task<Void, Never>?) {
            let previous = lock.withLock { () -> Task<Void, Never>? in
                let old = updateListenerTask; updateListenerTask = task; return old
            }
            previous?.cancel()
        }

        func setSubscriptionStatusTask(_ task: Task<Void, Never>?) {
            let previous = lock.withLock { () -> Task<Void, Never>? in
                let old = subscriptionStatusTask; subscriptionStatusTask = task; return old
            }
            previous?.cancel()
        }

        func setRefundCheckTask(_ task: Task<Void, Never>?) {
            let previous = lock.withLock { () -> Task<Void, Never>? in
                let old = refundCheckTask; refundCheckTask = task; return old
            }
            previous?.cancel()
        }

        func setPostDeliveryRefreshTask(_ task: Task<Void, Never>?) {
            let previous = lock.withLock { () -> Task<Void, Never>? in
                let old = postDeliveryRefreshTask; postDeliveryRefreshTask = task; return old
            }
            previous?.cancel()
        }

        func setProductsLoadCancel(_ cancel: (@Sendable () -> Void)?) {
            lock.withLock { productsLoadCancel = cancel }
        }

        func setActiveRefresh(_ refresh: SharedEntitlementRefresh?) {
            lock.withLock { activeEntitlementRefresh = refresh }
        }

        func setForegroundObserver(_ observer: NSObjectProtocol?) {
            lock.withLock { foregroundObserver = observer }
        }

        func shutdown() {
            let (t1, t2, t2b, t3, t4, cancelProducts, refresh, obs) = lock.withLock {
                let res = (initTask, updateListenerTask, subscriptionStatusTask, refundCheckTask, postDeliveryRefreshTask, productsLoadCancel, activeEntitlementRefresh, foregroundObserver)
                initTask = nil
                updateListenerTask = nil
                subscriptionStatusTask = nil
                refundCheckTask = nil
                postDeliveryRefreshTask = nil
                productsLoadCancel = nil
                activeEntitlementRefresh = nil
                foregroundObserver = nil
                return res
            }
            t1?.cancel()
            t2?.cancel()
            t2b?.cancel()
            t3?.cancel()
            t4?.cancel()
            cancelProducts?()
            refresh?.abandonAndCancel(superseded: false)
            if let obs {
                NotificationCenter.default.removeObserver(obs)
            }
        }
    }

    /// 跨执行器线性化的单飞权益刷新协调器。
    ///
    /// 核心不变量：
    /// - 锁内绝不调用 `continuation.resume` 或 `task.cancel`（防死锁）；
    /// - 每个等待者通过 `onCancel` 同步递减 `activeWaiterCount`，一旦最后一个有效等待者取消，
    ///   `isAbandoned` 立即置位，即便 worker 已在 MainActor 排队也无法通过 `tryBeginCommit()` 提交；
    /// - 每个 continuation 保证恰好被恢复一次。
    private final class SharedEntitlementRefresh: @unchecked Sendable {
        let assignedScanRevision: Int
        let entryCommittedRevision: Int
        let entryResetEpoch: Int
        let entrySnapshotEpoch: UInt64
        let entryNamespaceVersion: UInt64
        let entryResetRegistryGeneration: UInt64
        private let lock = NSLock()
        private var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]
        private var cancelledWaiters: Set<UUID> = []
        private var activeWaiterCount = 0
        private var abandoned = false
        private var committed = false
        private var _superseded = false
        private var _replacement: SharedEntitlementRefresh?
        private var completedResult: Result<Void, Error>?
        private var task: Task<Void, Never>?

        init(
            assignedScanRevision: Int,
            entryCommittedRevision: Int,
            entryResetEpoch: Int,
            entrySnapshotEpoch: UInt64,
            entryNamespaceVersion: UInt64,
            entryResetRegistryGeneration: UInt64
        ) {
            self.assignedScanRevision = assignedScanRevision
            self.entryCommittedRevision = entryCommittedRevision
            self.entryResetEpoch = entryResetEpoch
            self.entrySnapshotEpoch = entrySnapshotEpoch
            self.entryNamespaceVersion = entryNamespaceVersion
            self.entryResetRegistryGeneration = entryResetRegistryGeneration
        }

        var isSuperseded: Bool { lock.withLock { _superseded } }
        var isAbandoned: Bool { lock.withLock { abandoned } }
        var replacement: SharedEntitlementRefresh? { lock.withLock { _replacement } }
        var completedResultSnapshot: Result<Void, Error>? { lock.withLock { completedResult } }
        var currentActiveWaiterCount: Int { lock.withLock { activeWaiterCount } }

        func markSuperseded() {
            lock.withLock { _superseded = true }
        }

        func setReplacement(_ next: SharedEntitlementRefresh) {
            lock.withLock { _replacement = next }
        }

        func setTask(_ newTask: Task<Void, Never>) {
            let shouldCancel = lock.withLock { () -> Bool in
                task = newTask
                return abandoned || completedResult != nil
            }
            if shouldCancel {
                newTask.cancel()
            }
        }

        func registerWaiterIntent() -> Bool {
            lock.withLock {
                guard completedResult == nil, !abandoned, !_superseded else { return false }
                activeWaiterCount += 1
                return true
            }
        }

        func attachContinuation(_ id: UUID, continuation: CheckedContinuation<Void, Error>) {
            let immediate: Result<Void, Error>? = lock.withLock {
                if let completedResult {
                    return completedResult
                }
                if cancelledWaiters.remove(id) != nil {
                    return .failure(CancellationError())
                }
                waiters[id] = continuation
                return nil
            }
            if let immediate {
                continuation.resume(with: immediate)
            }
        }

        /// 在 `onCancel` 中同步调用（可能来自任意执行器）：立即记录取消并唤醒该等待者。
        /// 返回 `true` 表示所有等待者均已取消且尚未提交，调用方应同步清理活跃指针。
        @discardableResult
        func cancelWaiter(_ id: UUID) -> Bool {
            let (cont, taskToCancel, becameAbandoned) = lock.withLock {
                () -> (CheckedContinuation<Void, Error>?, Task<Void, Never>?, Bool) in
                let removed = waiters.removeValue(forKey: id)
                if removed == nil && completedResult == nil {
                    cancelledWaiters.insert(id)
                }
                if activeWaiterCount > 0 {
                    activeWaiterCount -= 1
                }
                var cancelTask: Task<Void, Never>? = nil
                var newlyAbandoned = false
                if activeWaiterCount == 0 && !committed && completedResult == nil {
                    abandoned = true
                    newlyAbandoned = true
                    cancelTask = task
                }
                return (removed, cancelTask, newlyAbandoned)
            }
            cont?.resume(throwing: CancellationError())
            taskToCancel?.cancel()
            return becameAbandoned
        }

        /// 提交前原子确认仍有未取消等待者且未被替代/放弃。
        func tryBeginCommit() -> Bool {
            lock.withLock {
                guard !abandoned, !_superseded, activeWaiterCount > 0, completedResult == nil else {
                    return false
                }
                committed = true
                return true
            }
        }

        func abandonAndCancel(superseded: Bool) {
            let (pending, taskToCancel) = lock.withLock {
                () -> ([CheckedContinuation<Void, Error>], Task<Void, Never>?) in
                if superseded { _superseded = true }
                abandoned = true
                let t = task
                guard completedResult == nil else { return ([], t) }
                completedResult = .failure(CancellationError())
                let list = Array(waiters.values)
                waiters.removeAll()
                cancelledWaiters.removeAll()
                return (list, t)
            }
            taskToCancel?.cancel()
            for cont in pending {
                cont.resume(throwing: CancellationError())
            }
        }

        func finish(with result: Result<Void, Error>) {
            let pending = lock.withLock { () -> [CheckedContinuation<Void, Error>] in
                guard completedResult == nil else { return [] }
                completedResult = result
                let list = Array(waiters.values)
                waiters.removeAll()
                cancelledWaiters.removeAll()
                return list
            }
            for cont in pending {
                cont.resume(with: result)
            }
        }
    }

    private struct EntitlementSourceKey: Hashable, Sendable {
        let productID: String
        /// 同一商品的不同交易链/所有权来源（例如本人购买 vs 家庭共享）分开建档，防止撤销其一误删另一独立来源。
        let chainID: UInt64?
        let ownershipKind: Int

        init(productID: String, originalID: UInt64?, ownershipType: Transaction.OwnershipType?) {
            self.productID = productID
            self.chainID = originalID
            switch ownershipType {
            case .familyShared?: self.ownershipKind = 2
            case .purchased?: self.ownershipKind = 1
            default: self.ownershipKind = 0
            }
        }
    }

    private struct EntitlementRecord: Sendable {
        let key: EntitlementSourceKey
        let productID: String
        let productType: Product.ProductType
        let id: UInt64?
        let originalID: UInt64?
        let purchaseDate: Date?
        let signedDate: Date?
        let expirationDate: Date?
        let isTrial: Bool
        let isZeroPriceLifetime: Bool
        let ownershipType: Transaction.OwnershipType?
        /// 仅在由权威 `Transaction.currentEntitlements` 快照证明仍有权（如账单宽限期）时为真。
        let provenByCurrentEntitlements: Bool
        /// 记录观察到账单宽限的时间与（若已验证续订信息）宽限截止时间及续订信息签名版本（R8 P0-7）。
        var graceObservedAt: Date?
        var gracePeriodExpirationDate: Date?
        var graceVerifiedSignedDate: Date?
        /// 记录该内存活跃记录建立/更新时所属的完整快照纪元与共享命名空间版本，
        /// 以及是否已完成共享持久层确认提交（仅确认提交后才晋升目标版本，R8 P0-1 / P0-3）。
        var observedAtSnapshotEpoch: UInt64
        var observedAtNamespaceVersion: UInt64
        var isPersistedInSharedStore: Bool
        /// 本来源自身最近一次被权威交付/完整扫描确认的验证时间（R11 P1-4）。
        var lastVerifiedAt: Date?
        let transaction: Transaction?
    }

    private struct BatchSortKey: Comparable {
        let hasPurchaseDate: Int
        let purchaseTime: Double
        let hasExpirationDate: Int
        let expirationTime: Double
        let hasSignedDate: Int
        let signedTime: Double
        let hasID: Int
        let idValue: UInt64
        /// 0: 仅过期负项；1: 活跃正项；2: 同版本升级标记；3: 同版本已验证撤销
        let precedenceRank: Int

        static func < (lhs: BatchSortKey, rhs: BatchSortKey) -> Bool {
            if lhs.hasPurchaseDate != rhs.hasPurchaseDate { return lhs.hasPurchaseDate < rhs.hasPurchaseDate }
            if lhs.purchaseTime != rhs.purchaseTime { return lhs.purchaseTime < rhs.purchaseTime }
            if lhs.hasExpirationDate != rhs.hasExpirationDate { return lhs.hasExpirationDate < rhs.hasExpirationDate }
            if lhs.expirationTime != rhs.expirationTime { return lhs.expirationTime < rhs.expirationTime }
            if lhs.hasSignedDate != rhs.hasSignedDate { return lhs.hasSignedDate < rhs.hasSignedDate }
            if lhs.signedTime != rhs.signedTime { return lhs.signedTime < rhs.signedTime }
            if lhs.hasID != rhs.hasID { return lhs.hasID < rhs.hasID }
            if lhs.idValue != rhs.idValue { return lhs.idValue < rhs.idValue }
            return lhs.precedenceRank < rhs.precedenceRank
        }
    }

    private final class ProductsLoadFlight: @unchecked Sendable {
        let generation: Int
        let resetEpoch: Int
        let task: Task<[Product], Error>
        private let lock = NSLock()
        private var activeWaiters: Set<UUID> = []
        private var waiterContinuations: [UUID: CheckedContinuation<[Product], Error>] = [:]
        private var cancelledWaiters: Set<UUID> = []
        private var completedResult: Result<[Product], Error>?
        private var cancelled = false
        private var _applied = false

        init(generation: Int, resetEpoch: Int, task: Task<[Product], Error>) {
            self.generation = generation
            self.resetEpoch = resetEpoch
            self.task = task
            Task { [weak self] in
                let result: Result<[Product], Error>
                do {
                    result = .success(try await task.value)
                } catch {
                    result = .failure(error)
                }
                self?.finish(with: result)
            }
        }

        var isTerminated: Bool {
            lock.withLock { cancelled || completedResult != nil }
        }

        var currentWaiterCount: Int {
            lock.withLock { activeWaiters.count }
        }

        var applied: Bool {
            get { lock.withLock { _applied } }
            set { lock.withLock { _applied = newValue } }
        }

        /// 原子认领本次共享请求的唯一发布权，防止多个并发等待者重复发布与重复查询元数据（R5 P2-1）。
        func tryClaimApply() -> Bool {
            lock.withLock {
                guard !_applied else { return false }
                _applied = true
                return true
            }
        }

        /// 注册等待者；若该请求已被取消或已完成则拒绝复用，防止新调用者挂接到已终止任务（R4 P2-1 / R11 P1-8）。
        func registerWaiter(_ id: UUID) -> Bool {
            lock.withLock {
                guard !cancelled, completedResult == nil else { return false }
                activeWaiters.insert(id)
                return true
            }
        }

        /// 按等待者独立挂起与取消：任一等待者取消立即抛出 CancellationError，
        /// 仅在最后一名等待者退出时才取消底层商品加载任务（R11 P1-8）。
        func awaitResult(waiterID: UUID) async throws -> [Product] {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<[Product], Error>) in
                    let immediate: Result<[Product], Error>? = lock.withLock {
                        if let completedResult {
                            activeWaiters.remove(waiterID)
                            return completedResult
                        }
                        if cancelledWaiters.remove(waiterID) != nil || Task.isCancelled {
                            activeWaiters.remove(waiterID)
                            return .failure(CancellationError())
                        }
                        waiterContinuations[waiterID] = cont
                        return nil
                    }
                    if let immediate {
                        cont.resume(with: immediate)
                    }
                }
            } onCancel: {
                self.cancelWaiter(waiterID)
            }
        }

        private func cancelWaiter(_ id: UUID) {
            let (contToCancel, shouldCancelUnderlying): (CheckedContinuation<[Product], Error>?, Bool) = lock.withLock {
                activeWaiters.remove(id)
                let cont = waiterContinuations.removeValue(forKey: id)
                if cont == nil && completedResult == nil {
                    cancelledWaiters.insert(id)
                }
                var cancelUnderlying = false
                if activeWaiters.isEmpty && completedResult == nil && !cancelled {
                    cancelled = true
                    cancelUnderlying = true
                }
                return (cont, cancelUnderlying)
            }
            contToCancel?.resume(throwing: CancellationError())
            if shouldCancelUnderlying {
                task.cancel()
            }
        }

        /// 按等待者 ID 幂等注销（最多生效一次），避免 onCancel 与正常返回双重递减（R4 P2-1）。
        func unregisterWaiter(_ id: UUID, cancelIfEmpty: Bool) {
            let shouldCancel = lock.withLock { () -> Bool in
                guard activeWaiters.remove(id) != nil else { return false }
                if cancelIfEmpty && activeWaiters.isEmpty && completedResult == nil {
                    cancelled = true
                    return true
                }
                return false
            }
            if shouldCancel {
                task.cancel()
            }
        }

        private func finish(with result: Result<[Product], Error>) {
            let pending: [CheckedContinuation<[Product], Error>] = lock.withLock {
                guard completedResult == nil else { return [] }
                completedResult = result
                let list = Array(waiterContinuations.values)
                waiterContinuations.removeAll()
                activeWaiters.removeAll()
                cancelledWaiters.removeAll()
                return list
            }
            for cont in pending {
                cont.resume(with: result)
            }
        }

        func cancelUnderlying() {
            let pending: [CheckedContinuation<[Product], Error>] = lock.withLock {
                cancelled = true
                guard completedResult == nil else { return [] }
                completedResult = .failure(CancellationError())
                let list = Array(waiterContinuations.values)
                waiterContinuations.removeAll()
                activeWaiters.removeAll()
                cancelledWaiters.removeAll()
                return list
            }
            task.cancel()
            for cont in pending {
                cont.resume(throwing: CancellationError())
            }
        }
    }

    @ObservationIgnored private let lifecycle = TaskLifecycleHolder()
    @ObservationIgnored private var activeEntitlementRefresh: SharedEntitlementRefresh?
    @ObservationIgnored private var productsLoadGeneration = 0
    @ObservationIgnored private var activeProductsLoad: ProductsLoadFlight?
    @ObservationIgnored private var activeEntitlementRecords: [EntitlementSourceKey: EntitlementRecord] = [:]
    /// 离线缓存还原的订阅商品 ID（独立于已验证记录 `activeEntitlementRecords`，绝不会被无关交易误升格为已验证订阅）。
    @ObservationIgnored private var offlineCachedSubscriptionIDs: Set<String> = []
    /// 逐来源维护的离线缓存来源键（storageKey），确保单来源正投递/退款不误删同商品其他独立离线来源（R5 P1-1）。
    @ObservationIgnored private var offlineCachedSources: Set<String> = []
    /// 已验证撤销的交易 ID 集合（同步持久化至耐久层，防止重启后旧正载荷重放或旧退款误删复购）。
    @ObservationIgnored private var revokedTransactionIDs: Set<UInt64> = []
    /// 已验证撤销交易元数据（productID / signedDate），支持旧缓存升级半写入恢复与防迟到完整快照解除墓碑。
    @ObservationIgnored private var revokedTransactionMeta: [UInt64: PurchaseCache.RevokedTransactionMeta] = [:]
    /// 同进程内已观察到 `isUpgraded == true` 的交易 ID 集合，防止同 ID 旧正载荷重放。
    @ObservationIgnored private var upgradedTransactionIDs: Set<UInt64> = []
    /// 按独立来源 `(productID, ownershipKind, chainID)` 持久化的活跃交易版本摘要。
    @ObservationIgnored private var persistedSourceVersions: [String: PurchaseCache.PersistedSourceVersion] = [:]
    /// 持久化保留的已知账单宽限截止时间（含已过期截止时间），防止后续完整快照重新激活已过期宽限（R5 P1-5）。
    @ObservationIgnored private var knownGraceDeadlines: [UInt64: PurchaseCache.GraceDeadlineRecord] = [:]
    private struct PendingPersistenceObligations: OptionSet, Sendable {
        let rawValue: Int
        static let purchases           = PendingPersistenceObligations(rawValue: 1 << 0)
        static let lifetime            = PendingPersistenceObligations(rawValue: 1 << 1)
        static let tombstones          = PendingPersistenceObligations(rawValue: 1 << 2)
        static let history             = PendingPersistenceObligations(rawValue: 1 << 3)
        static let versions            = PendingPersistenceObligations(rawValue: 1 << 4)
        static let ledger              = PendingPersistenceObligations(rawValue: 1 << 5)
        static let validationTimeWrite = PendingPersistenceObligations(rawValue: 1 << 6)
        static let validationTimeClear = PendingPersistenceObligations(rawValue: 1 << 7)
        static let watermarks          = PendingPersistenceObligations(rawValue: 1 << 8)
        static let reversals           = PendingPersistenceObligations(rawValue: 1 << 9)
    }

    /// 本实例已同步到的命名空间完整快照纪元、单调变更版本与进程重置代数（R9 P0-5 / R6 P0-1 / P0-2）。
    @ObservationIgnored private var localSnapshotEpoch: UInt64 = 0
    @ObservationIgnored private var localNamespaceVersion: UInt64 = 0
    @ObservationIgnored private var localNamespaceResetGeneration: UInt64 = 0
    /// 按交易 ID 记录尚未满足的持久化义务：区分写入/清除等具体义务，仅实际满足后才解除（R8 P1-2）。
    @ObservationIgnored private var pendingPersistenceByID: [UInt64: PendingPersistenceObligations] = [:]
    /// 按交易链保存的最新已确认负版本水位线，阻止旧正交易在同链更新退款/升级后重放（R8 P0-2 / R9 P0-3）。
    @ObservationIgnored private var chainNegativeWatermarks: [String: PurchaseCache.ChainNegativeWatermark] = [:]
    /// 已被更新完整正快照合法解除的撤销交易 ID 及解除签名时间（跨实例同步解除旧墓碑，R8 P1-1）。
    @ObservationIgnored private var revokedReversals: [UInt64: Date] = [:]
    /// 订阅组状态单调请求序号与最后已发布请求序号：按请求顺序裁决并发发布与失败清理（R9 P0-2 / R8 P1-6）。
    @ObservationIgnored private var groupStatusRequestCounter: UInt64 = 0
    @ObservationIgnored private var lastPublishedGroupStatusRequestID: UInt64 = 0
    /// 已验证续订意图/组状态所绑定的具体订阅来源、交易 ID 与续订签名时间（R9 P1-5 / R11 P1-6）。
    @ObservationIgnored private var renewalMetadataSourceKey: EntitlementSourceKey? = nil
    @ObservationIgnored private var renewalMetadataTransactionID: UInt64? = nil
    @ObservationIgnored private var renewalMetadataSignedDate: Date? = nil
    /// 本实例已实际发出 `.purchaseRefunded` 通知的交易 ID，确保持久化失败重试成功后不丢通知且重复退款不重发（R11 P1-9）。
    @ObservationIgnored private var notifiedRefundedTransactionIDs: Set<UInt64> = []
    /// 促销签名器代次：切换或清空签名器时递增，阻止旧签名器挂起返回的结果进入购买（R8 P1-8）。
    @ObservationIgnored private var promotionalOfferSignerGeneration: UInt64 = 0

    struct GroupStatusFetchResult: Sendable {
        let snapshots: [VerifiedSubscriptionStatusSnapshot]
        let winBackOfferIDs: [String]
    }

    /// 仅供 `@testable` 异步确定性交错测试注入：覆盖生产组状态拉取与单飞等待同步点（生产默认 nil）。
    @ObservationIgnored internal var testGroupStatusGroupsOverride: [String]? = nil
    @ObservationIgnored internal var testGroupStatusFetcherOverride: (@Sendable (String) async throws -> GroupStatusFetchResult)? = nil
    @ObservationIgnored internal var testBeforeSharedRefreshAttachHook: (@Sendable () async -> Void)? = nil
    @ObservationIgnored internal var testAfterSharedRefreshIntentBeforeAttachHook: (@Sendable () -> Void)? = nil
    @ObservationIgnored internal var testBeforeSharedRefreshFollowHook: (@Sendable () async -> Void)? = nil
    @ObservationIgnored internal var testBeforeSharedRefreshCommitHook: (@Sendable () async -> Void)? = nil
    @ObservationIgnored internal var testOnSharedRefreshWorkerFinished: (@Sendable () -> Void)? = nil

    internal var activeProductsLoadWaiterCountForTesting: Int {
        activeProductsLoad?.currentWaiterCount ?? 0
    }

    internal static func setTestOnSignerQueuedHook(_ hook: (@Sendable () -> Void)?) {
        SignerSerializationRegistry.shared.setTestOnQueuedHook(hook)
    }

    // MARK: - Service Dependencies

    private let config: StoreKitConfiguration
    private let purchaseCache: PurchaseCacheProtocol
    @ObservationIgnored private let durability: any PurchaseCacheDurabilityBacking
    private let pricingFormatter: PricingFormatter
    private let storeKitService: StoreKitServiceProtocol
    @ObservationIgnored private var promotionalOfferSigner: PromotionalOfferSigning?

    /// 每次真实已提交的权益变更或全量清理递增（与未提交的扫描请求版本分离，R6 P0-5）。
    private var entitlementRevision = 0
    /// 每次发起新权益扫描时递增，用于区分不同扫描请求而不影响已提交权益版本（R6 P0-5）。
    @ObservationIgnored private var scanRequestRevision = 0
    /// 仅在 `clearOfflineCache()` 时递增，禁止被替换或挂起的旧请求跨重置重新开流。
    @ObservationIgnored private var resetEpoch = 0
    private enum PersistenceError: Error { case writeFailed }

    private static func clampedDelayNanoseconds(_ seconds: TimeInterval) -> UInt64 {
        guard seconds.isFinite, seconds > 0 else { return 0 }
        let maxSeconds = Double(UInt64.max / 1_000_000_000)
        return UInt64(min(seconds, maxSeconds) * 1_000_000_000)
    }

    // MARK: - Catalog Helpers

    private var subscriptionProductIDSet: Set<String> {
        Set(catalog.subscriptionIDs.values.filter { !$0.isEmpty })
    }

    private var lifetimeProductIDSet: Set<String> {
        Set(catalog.lifetimeProductIDs())
    }

    private func lifetimePurchases(from purchases: Set<String>) -> Set<String> {
        purchases.intersection(lifetimeProductIDSet)
    }

    private func subscriptionPurchases(from purchases: Set<String>) -> Set<String> {
        purchases.intersection(subscriptionProductIDSet)
    }

    // MARK: - Entitlement facts (fed into EntitlementStateResolver)

    private var entitlementHasActiveSubscription = false
    private var entitlementIsTrial = false
    private var entitlementWillAutoRenew = true
    @ObservationIgnored private var renewalInfoVerified = false

    private func hasDurableLifetime() -> Bool {
        !lifetimePurchases(from: purchasedProductIDs).isEmpty
    }

    private func hadSubscriptionHistory() -> Bool {
        !purchaseCache.getSubscriptionHistory().isEmpty
    }

    private func hasOfflineEvidence() -> Bool {
        guard subscriptionGroupStatus != .revoked else { return false }
        let protection = effectiveOfflineProtectionStatus(ledger: durability.getEntitlementLedger(), now: Date())
        return protection.isProtected && !offlineCachedSubscriptionIDs.isEmpty
    }

    private func resolvedWillAutoRenew(hasActiveSubscription: Bool) -> Bool {
        guard hasActiveSubscription else { return true }
        return renewalInfoVerified ? entitlementWillAutoRenew : true
    }

    private func saveCachedUserStatus() {
        purchaseCache.setCachedUserStatus(userStatus)
    }

    private var lastValidationTime: Date? {
        get { purchaseCache.getLastValidationTime() }
        set { purchaseCache.setLastValidationTime(newValue) }
    }

    // MARK: - Login State Protection

    private var lastLoginRejectionTime: Date? {
        get { purchaseCache.getLastLoginRejectionTime() }
        set { purchaseCache.setLastLoginRejectionTime(newValue) }
    }

    private var lastForegroundCheckTime: Date? {
        get { purchaseCache.getLastForegroundCheckTime() }
        set { purchaseCache.setLastForegroundCheckTime(newValue) }
    }

    private var isInLoginCooldown: Bool { purchaseCache.isInLoginCooldown() }

    private func isUserCancellationError(_ error: Error) -> Bool {
        if let skError = error as? StoreKitError, case .userCancelled = skError {
            return true
        }
        if let storeError = error as? StoreError, case .userCancelled = storeError {
            return true
        }
        let nsError = error as NSError
        if nsError.domain == "ASDErrorDomain" && nsError.code == 500 { return true }
        if nsError.domain == SKErrorDomain && nsError.code == SKError.paymentCancelled.rawValue { return true }
        if nsError.domain == NSCocoaErrorDomain && nsError.code == NSUserCancelledError { return true }
        return false
    }

    private func isNetworkError(_ error: Error) -> Bool {
        if let skError = error as? StoreKitError, case .networkError = skError {
            return true
        }
        if let storeError = error as? StoreError, case .networkError = storeError {
            return true
        }
        let nsError = error as NSError
        return nsError.domain == NSURLErrorDomain
    }

    private enum StoreKitErrorHandlingResult {
        case userCancelled
        case networkError
        case unknown(Error)
        var shouldFallbackToCache: Bool {
            switch self {
            case .userCancelled, .networkError, .unknown: return true
            }
        }
    }

    private func handleStoreKitError(_ error: Error) -> StoreKitErrorHandlingResult {
        if isUserCancellationError(error) {
            lastLoginRejectionTime = Date()
            return .userCancelled
        }
        if isNetworkError(error) { return .networkError }
        return .unknown(error)
    }

    private func normalizeStoreError(_ error: Error, recordLoginCooldown: Bool = true) -> StoreError {
        if let storeError = error as? StoreError { return storeError }
        if isUserCancellationError(error) {
            if recordLoginCooldown {
                lastLoginRejectionTime = Date()
            }
            return .userCancelled
        }
        if isNetworkError(error) { return .networkError }
        return .unknown
    }

    // MARK: - Initialization

    public convenience init(
        catalog: PurchaseCatalog,
        config: StoreKitConfiguration = .current,
        purchaseCache: PurchaseCacheProtocol? = nil,
        pricingFormatter: PricingFormatter? = nil,
        storeKitService: StoreKitServiceProtocol? = nil,
        promotionalOfferSigner: PromotionalOfferSigning? = nil
    ) {
        self.init(
            catalog: catalog,
            config: config,
            purchaseCache: purchaseCache,
            sidecarUserDefaults: UserDefaults.standard,
            pricingFormatter: pricingFormatter,
            storeKitService: storeKitService,
            promotionalOfferSigner: promotionalOfferSigner
        )
    }

    internal init(
        catalog: PurchaseCatalog,
        config: StoreKitConfiguration = .current,
        purchaseCache: PurchaseCacheProtocol? = nil,
        sidecarUserDefaults: UserDefaultsProtocol,
        pricingFormatter: PricingFormatter? = nil,
        storeKitService: StoreKitServiceProtocol? = nil,
        promotionalOfferSigner: PromotionalOfferSigning? = nil
    ) {
        self.catalog = catalog
        self.config = config
        let resolvedCache = purchaseCache ?? PurchaseCache(config: config)
        self.purchaseCache = resolvedCache
        self.durability = CustomCacheDurabilityFactory.backing(
            for: resolvedCache,
            config: config,
            sidecarUserDefaults: sidecarUserDefaults
        )
        self.pricingFormatter = pricingFormatter ?? PricingFormatter()
        self.storeKitService = storeKitService ?? RealStoreKitService()
        self.promotionalOfferSigner = promotionalOfferSigner

        restoreStateFromCache()
        lifecycle.setUpdateListenerTask(listenForTransactions())
        lifecycle.setSubscriptionStatusTask(listenForSubscriptionStatusChanges())

        let initDelayNanoseconds = Self.clampedDelayNanoseconds(config.storeKitInitDelay)
        let entryResetEpoch = self.resetEpoch
        let ownerRef = WeakManagerRef(self)
        let startupTask = Task {
            if initDelayNanoseconds > 0 {
                do {
                    try await Task.sleep(nanoseconds: initDelayNanoseconds)
                } catch {
                    return
                }
            }
            guard !Task.isCancelled else { return }

            // 商品加载与静默权益校验相互独立并发执行，且所有挂起等待期间均不强持有 manager（P1-05 / R4 P2-1）。
            let productChild = Task {
                let waiterID = UUID()
                let flight: ProductsLoadFlight? = await MainActor.run {
                    guard let owner = ownerRef.value, !Task.isCancelled, owner.resetEpoch == entryResetEpoch else { return nil }
                    if !owner.products.isEmpty { return nil }
                    return owner.acquireOrStartProductsLoadFlight(
                        forceRefresh: false,
                        entryResetEpoch: entryResetEpoch,
                        waiterID: waiterID
                    )
                }
                guard let flight else { return }
                let fetched: [Product]
                do {
                    fetched = try await flight.awaitResult(waiterID: waiterID)
                    flight.unregisterWaiter(waiterID, cancelIfEmpty: false)
                } catch is CancellationError {
                    await MainActor.run {
                        if let owner = ownerRef.value,
                           owner.activeProductsLoad?.generation == flight.generation,
                           flight.isTerminated {
                            owner.activeProductsLoad = nil
                            owner.lifecycle.setProductsLoadCancel(nil)
                        }
                    }
                    return
                } catch {
                    flight.unregisterWaiter(waiterID, cancelIfEmpty: false)
                    await MainActor.run {
                        if let owner = ownerRef.value,
                           owner.activeProductsLoad?.generation == flight.generation,
                           flight.isTerminated {
                            owner.activeProductsLoad = nil
                            owner.lifecycle.setProductsLoadCancel(nil)
                        }
                    }
                    storeLog.error("Failed to load products during initialization: \(String(describing: error), privacy: .public)")
                    return
                }
                guard !Task.isCancelled else { return }
                let shouldRefreshMetadata: Bool = await MainActor.run {
                    guard let owner = ownerRef.value, !Task.isCancelled, owner.resetEpoch == flight.resetEpoch else { return false }
                    do {
                        return try owner.applyLoadedProductsSynchronously(
                            fetched,
                            flight: flight
                        )
                    } catch is CancellationError {
                        return false
                    } catch {
                        storeLog.error("Failed to apply products during initialization: \(String(describing: error), privacy: .public)")
                        return false
                    }
                }
                guard shouldRefreshMetadata, !Task.isCancelled else { return }
                await Self.refreshMetadataWithoutRetainingOwner(
                    ownerRef: ownerRef,
                    expectedResetEpoch: flight.resetEpoch,
                    expectedGeneration: flight.generation,
                    expectedRevision: nil,
                    recalculateStatus: true,
                    optimizeOffer: false,
                    loadPromotionalOffers: true,
                    skipStatusWhenProductsEmpty: true
                )
            }

            let entitlementChild = Task {
                do {
                    try await Self.runSharedRefreshFollowingSupersede(
                        ownerRef: ownerRef,
                        forceRestart: false,
                        entryResetEpoch: entryResetEpoch
                    )
                } catch is CancellationError {
                    return
                } catch {
                    storeLog.info("Silent entitlement refresh did not complete: \(String(describing: error), privacy: .public)")
                    return
                }
                guard !Task.isCancelled else { return }
                await Self.refreshMetadataWithoutRetainingOwner(
                    ownerRef: ownerRef,
                    expectedResetEpoch: entryResetEpoch,
                    expectedGeneration: nil,
                    expectedRevision: nil,
                    recalculateStatus: true,
                    optimizeOffer: false
                )
            }

            await withTaskCancellationHandler {
                await productChild.value
                await entitlementChild.value
            } onCancel: {
                productChild.cancel()
                entitlementChild.cancel()
            }

            guard !Task.isCancelled else { return }
            await Self.optimizeOfferWithoutRetainingOwner(
                ownerRef: ownerRef,
                expectedResetEpoch: entryResetEpoch
            )
        }
        lifecycle.setInitTask(startupTask)

#if canImport(UIKit) && !os(watchOS)
        let observer = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task {
                await Self.handleForegroundNotificationWithoutRetainingOwner(ownerRef: ownerRef)
            }
        }
        lifecycle.setForegroundObserver(observer)
#endif
    }

    deinit {
        lifecycle.shutdown()
    }

    // MARK: - State Restore

    private func isGraceDeadlineExpired(
        graceObservedAt: Date?,
        gracePeriodExpirationDate: Date?,
        now: Date
    ) -> Bool {
        // 已知验证过的账单宽限截止时间优先；仅在缺失明确截止时间时才使用有界推断策略（R5 P1-5）。
        if let graceEnd = gracePeriodExpirationDate {
            return graceEnd <= now
        }
        if let observedAt = graceObservedAt {
            let maxGraceWindow: TimeInterval = config.maxOfflineGracePeriod > 0
                ? min(config.maxOfflineGracePeriod, 16 * 86400)
                : 16 * 86400
            let elapsed = now.timeIntervalSince(observedAt)
            if elapsed < 0 || elapsed >= maxGraceWindow {
                return true
            }
        }
        return false
    }

    private func resolvedGraceDeadline(
        graceObservedAt: Date?,
        gracePeriodExpirationDate: Date?,
        graceVerifiedSignedDate: Date?,
        transactionID: UInt64?
    ) -> PurchaseCache.GraceDeadlineRecord {
        let local = PurchaseCache.GraceDeadlineRecord(
            graceObservedAt: graceObservedAt,
            gracePeriodExpirationDate: gracePeriodExpirationDate,
            verifiedSignedDate: graceVerifiedSignedDate
        )
        if let id = transactionID, let known = knownGraceDeadlines[id] {
            return PurchaseCache.mergeGraceDeadline(existing: local, incoming: known)
        }
        return local
    }

    private func isPersistedSourceGraceExpired(_ source: PurchaseCache.PersistedSourceVersion, now: Date) -> Bool {
        let merged = resolvedGraceDeadline(
            graceObservedAt: source.graceObservedAt,
            gracePeriodExpirationDate: source.gracePeriodExpirationDate,
            graceVerifiedSignedDate: source.graceVerifiedSignedDate,
            transactionID: source.id
        )
        return isGraceDeadlineExpired(
            graceObservedAt: merged.graceObservedAt,
            gracePeriodExpirationDate: merged.gracePeriodExpirationDate,
            now: now
        )
    }

    private func evaluatePersistedProductStatus(
        _ productID: String,
        persistedSources: [String: PurchaseCache.PersistedSourceVersion],
        now: Date
    ) -> (isRevoked: Bool, isGraceExpired: Bool) {
        let sources = persistedSources.values.filter { $0.productID == productID }
        if !sources.isEmpty {
            let allSourcesRevoked = sources.allSatisfy { source in
                guard let id = source.id else { return false }
                return revokedTransactionIDs.contains(id)
            }
            if allSourcesRevoked {
                return (true, false)
            }
            let allSourcesDead = sources.allSatisfy { source in
                if let id = source.id, revokedTransactionIDs.contains(id) {
                    return true
                }
                return isPersistedSourceGraceExpired(source, now: now)
            }
            return (false, allSourcesDead)
        } else {
            let hasRevokedMeta = revokedTransactionMeta.contains { id, meta in
                meta.productID == productID && revokedTransactionIDs.contains(id)
            }
            // 旧缓存（无来源映射）下若存在尚未完成商品归属落盘的孤立撤销 ID，采取保守拒绝，堵住分键反向半写入（R5 P0-3）。
            if hasRevokedMeta || durability.hasUnmappedRevokedTransactionIDs() {
                return (true, false)
            }
            return (false, false)
        }
    }

    /// 跨同命名空间 manager 同步撤销墓碑、完整快照纪元、命名空间变更版本、已知宽限截止时间、
    /// 持久化来源与有效购买集合：既剪除被更新快照/新续订替代的旧记录（R6 P0-1 / P0-2），
    /// 也吸收另一实例新交付的独立权益（R6 P1-5），并在订阅全部失效时清理验证时间（R6 P1-7）。
    /// 区分自定义缓存缺少终身标记能力与显式写入 `false`，结合附属账本判定终身显式否决（R8 P1-3）。
    private func isExplicitLifetimeDenied(
        ledger: PurchaseCache.EntitlementLedger?,
        hasNewerEpoch: Bool,
        latestPersistedPurchases: Set<String>
    ) -> Bool {
        if let ledger, ledger.hasExplicitLifetimeDecision {
            if !ledger.hasLifetime { return true }
            // concrete PurchaseCache 仍以原始键 false 作为 fail-closed 约束；
            // 自定义缓存若采用协议默认 hasLifetimeEntitlement() == false，则不得将默认值误判为显式否决（R8 P1-3）。
            if durability.isConcretePurchaseCache && durability.hasExplicitLifetimeDecision && !purchaseCache.hasLifetimeEntitlement() {
                return true
            }
            return false
        }
        if durability.isConcretePurchaseCache && durability.hasExplicitLifetimeDecision && !purchaseCache.hasLifetimeEntitlement() {
            return true
        }
        return hasNewerEpoch && !purchaseCache.hasLifetimeEntitlement() && lifetimePurchases(from: latestPersistedPurchases).isEmpty
    }

    /// 构造账本验证时间：未获得续写权限的提交必须继承此前已确认账本中的验证时间，
    /// 绝不直接吸收未提交成功的原始验证时间键（R8 P0-6）。
    private func confirmedLedgerValidationTime(
        priorLedger: PurchaseCache.EntitlementLedger?,
        hasActiveOrOfflineSub: Bool,
        wroteValidationDate: Date?,
        clearedValidation: Bool
    ) -> Date? {
        guard hasActiveOrOfflineSub && !clearedValidation else { return nil }
        if let wroteValidationDate {
            return wroteValidationDate
        }
        if let priorLedger {
            return priorLedger.lastSubscriptionValidationTime
        }
        return purchaseCache.getLastValidationTime()
    }

    /// 每次来源集合发生变更后统一收敛订阅组状态、续订意图与用户状态，防止撤销/升级/过期后派生状态不一致（R8 P1-5）。
    private func reconcileDerivedGroupStatusAfterMutation(
        revokedAnySubscription: Bool,
        removedAnySubscription: Bool,
        complete: Bool = false
    ) {
        if entitlementHasActiveSubscription {
            if subscriptionGroupStatus != .subscribed && subscriptionGroupStatus != .inGracePeriod {
                subscriptionGroupStatus = .subscribed
            }
        } else if offlineCachedSubscriptionIDs.isEmpty {
            if revokedAnySubscription {
                subscriptionGroupStatus = .revoked
            } else if removedAnySubscription || complete || subscriptionGroupStatus == .subscribed || subscriptionGroupStatus == .inGracePeriod {
                subscriptionGroupStatus = .expired
            }
            renewalInfoVerified = false
            entitlementWillAutoRenew = true
        } else if revokedAnySubscription && subscriptionGroupStatus == .subscribed {
            subscriptionGroupStatus = .expired
            renewalInfoVerified = false
            entitlementWillAutoRenew = true
        }
    }

    private func syncSharedNamespaceCacheState(now: Date) {
        // 1) 先同步跨实例的墓碑解除记录，再合并共享撤销墓碑、链负水位线与宽限截止时间（R9 P1-1 / P0-3 / R8 P0-2 / P0-7）。
        let sharedReversals = durability.getRevokedReversals()
        for (id, revDate) in sharedReversals {
            if let existing = revokedReversals[id], existing.timeIntervalSince1970 >= revDate.timeIntervalSince1970 - Self.dateOrderingEpsilon {
                continue
            }
            revokedReversals[id] = revDate
        }
        var reversedAnySubscriptionTombstone = false
        // 移除本地已被另一实例更新完整正快照合法解除的旧墓碑与对应旧撤销水位线（保留本实例待持久化的更新撤销）。
        for (id, reversedDate) in revokedReversals {
            let hasPendingNewerLocalRevocation: Bool = {
                guard (pendingPersistenceByID[id] ?? []).contains(.tombstones),
                      let localSigned = revokedTransactionMeta[id]?.signedDate else { return false }
                return localSigned.timeIntervalSince1970 > reversedDate.timeIntervalSince1970 + Self.dateOrderingEpsilon
            }()
            if hasPendingNewerLocalRevocation { continue }
            let localMeta = revokedTransactionMeta[id]
            let localSigned = localMeta?.signedDate
            if localSigned == nil || localSigned!.timeIntervalSince1970 <= reversedDate.timeIntervalSince1970 + Self.dateOrderingEpsilon {
                let wasRemoved = revokedTransactionIDs.remove(id) != nil
                revokedTransactionMeta.removeValue(forKey: id)
                if let prod = localMeta?.productID, subscriptionProductIDSet.contains(prod), wasRemoved {
                    reversedAnySubscriptionTombstone = true
                }
                // 同步清除同 ID 已被合法解除的旧撤销水位线，避免后续无关提交将其写回账本（R9 P1-1）。
                let staleWMKeys = chainNegativeWatermarks.compactMap { key, wm -> String? in
                    guard wm.id == id, wm.isRevocation else { return nil }
                    if let wmSig = wm.signedDate, wmSig.timeIntervalSince1970 > reversedDate.timeIntervalSince1970 + Self.dateOrderingEpsilon {
                        return nil
                    }
                    return key
                }
                for key in staleWMKeys {
                    if let wm = chainNegativeWatermarks.removeValue(forKey: key),
                       subscriptionProductIDSet.contains(wm.productID) {
                        reversedAnySubscriptionTombstone = true
                    }
                }
            }
        }

        let sharedRevokedIDs = durability.getRevokedTransactionIDs()
        let sharedRevokedMeta = durability.getRevokedTransactionMeta()
        for id in sharedRevokedIDs {
            if let reversedDate = revokedReversals[id] {
                let metaSigned = sharedRevokedMeta[id]?.signedDate
                if metaSigned == nil || metaSigned!.timeIntervalSince1970 <= reversedDate.timeIntervalSince1970 + Self.dateOrderingEpsilon {
                    continue
                }
            }
            revokedTransactionIDs.insert(id)
        }
        for (id, incoming) in sharedRevokedMeta {
            if let reversedDate = revokedReversals[id],
               (incoming.signedDate == nil || incoming.signedDate!.timeIntervalSince1970 <= reversedDate.timeIntervalSince1970 + Self.dateOrderingEpsilon) {
                continue
            }
            if let existing = revokedTransactionMeta[id],
               let es = existing.signedDate,
               let ns = incoming.signedDate,
               es.timeIntervalSince1970 >= ns.timeIntervalSince1970 - Self.dateOrderingEpsilon {
                continue
            }
            revokedTransactionMeta[id] = incoming
        }

        upgradedTransactionIDs.formUnion(durability.getUpgradedTransactionIDs())
        for (key, wm) in durability.getChainNegativeWatermarks() {
            // 忽略已被同 ID 合法解除的旧撤销水位线（R9 P1-1）。
            if wm.isRevocation, let wmID = wm.id, let revDate = revokedReversals[wmID],
               (wm.signedDate == nil || wm.signedDate!.timeIntervalSince1970 <= revDate.timeIntervalSince1970 + Self.dateOrderingEpsilon) {
                continue
            }
            chainNegativeWatermarks[key] = PurchaseCache.newerChainNegativeWatermark(
                existing: chainNegativeWatermarks[key],
                incoming: wm
            )
            if wm.isUpgraded, let wmID = wm.id {
                upgradedTransactionIDs.insert(wmID)
            }
        }
        for (id, deadline) in durability.getKnownGraceDeadlines() {
            knownGraceDeadlines[id] = PurchaseCache.mergeGraceDeadline(
                existing: knownGraceDeadlines[id],
                incoming: deadline
            )
        }

        let rawResetGen = durability.getRawResetGeneration()
        let rawPersistedSources = durability.getRawActiveSourceVersions()
        let ledger = durability.getEntitlementLedger()
        // 仅依据独立持久化的显式重置代次识别“重置后残留旧账本/缺失账本”，
        // 绝不将普通完整快照的 namespaceVersionKey 写入失败（rawSnapshotEpoch 与 ledger 不一致）误判为完整重置（R11 P0-5）。
        let isPostResetStaleOrMissingLedger = rawResetGen > 0
            && (ledger == nil || rawResetGen > ledger!.resetGeneration)
        let effectiveLedger: PurchaseCache.EntitlementLedger? = isPostResetStaleOrMissingLedger ? nil : ledger
        let latestPersistedSources = isPostResetStaleOrMissingLedger ? [:] : durability.getActiveSourceVersions()
        persistedSourceVersions = latestPersistedSources
        let latestEpoch = durability.getSnapshotEpoch()
        let latestNamespaceVersion = durability.getNamespaceVersion()
        let currentResetGeneration = NamespaceResetRegistry.shared.generation(for: config.namespace)
        var latestPersistedPurchases = isPostResetStaleOrMissingLedger
            ? Set<String>()
            : purchaseCache.getLastValidPurchases().intersection(catalog.allProductIDs)
        if let effectiveLedger {
            latestPersistedPurchases.formIntersection(Set(effectiveLedger.purchases))
        }

        var mutated = false
        var revokedAnySubscription = false
        var removedAnySubscription = false

        let hasNewerEpoch = latestEpoch > localSnapshotEpoch
        let hasNewerNamespaceVersion = latestNamespaceVersion > localNamespaceVersion
        // 检测共享命名空间重置：即使重置期间 snapshotEpochKey 写失败，也能通过进程重置代数或显式重置代次识别重置（R11 P0-5 / R9 P0-5）。
        let hasNamespaceReset = currentResetGeneration > localNamespaceResetGeneration
            || isPostResetStaleOrMissingLedger
            || (hasNewerNamespaceVersion
                && effectiveLedger == nil
                && latestPersistedPurchases.isEmpty
                && latestPersistedSources.isEmpty
                && !purchaseCache.hasLifetimeEntitlement())

        if hasNamespaceReset {
            let hasActiveCurrentOffer: Bool = {
                if case .none = currentOffer { return false }
                return true
            }()
            if !activeEntitlementRecords.isEmpty
                || !offlineCachedSources.isEmpty
                || !offlineCachedSubscriptionIDs.isEmpty
                || !purchasedProductIDs.isEmpty
                || subscriptionGroupStatus == .revoked
                || !eligibleWinBackOfferIDs.isEmpty
                || !eligibleIntroductoryOfferProductIDs.isEmpty
                || hasActiveCurrentOffer {
                mutated = true
            }
            if activeEntitlementRecords.values.contains(where: { $0.productType == .autoRenewable }) || !offlineCachedSubscriptionIDs.isEmpty {
                removedAnySubscription = true
            }
            activeEntitlementRecords.removeAll()
            offlineCachedSources.removeAll()
            offlineCachedSubscriptionIDs.removeAll()
            purchasedProductIDs = []
            zeroPriceLifetimeProductIDs = []
            hasVerifiedCurrentEntitlements = false
            hasVerifiedRevocation = false
            subscriptionGroupStatus = .expired
            eligibleWinBackOfferIDs = []
            eligibleIntroductoryOfferProductIDs = []
            currentOffer = .none
            renewalMetadataSourceKey = nil
            renewalMetadataTransactionID = nil
            renewalMetadataSignedDate = nil
            renewalInfoVerified = false
            entitlementWillAutoRenew = true
            // 跨实例重置时同步清理旧宽限缓存、待办队列与通知去重集合，仅保留持久层重置后数据（R11 P1-7）。
            knownGraceDeadlines = durability.getKnownGraceDeadlines()
            pendingPersistenceByID.removeAll()
            notifiedRefundedTransactionIDs.removeAll()
            upgradedTransactionIDs = durability.getUpgradedTransactionIDs()
            upgradedTransactionIDs.formUnion(chainNegativeWatermarks.values.compactMap { $0.isUpgraded ? $0.id : nil })
            localNamespaceResetGeneration = currentResetGeneration
        }

        // 2) 逐来源收敛内存活跃记录：
        // - 已确认提交的记录（isPersistedInSharedStore == true）一旦在对称 fail-closed 来源交集中消失，立即淘汰，
        //   绝不因同商品还有其他活跃链或版本号未推进而残留复活（R8 P0-1 / P0-3 / 直接 clearAllCache）。
        // - 未提交成功的本地记录在共享纪元推进、共享存在更新版本或链负水位线更晚时淘汰（R8 P0-2 / P0-3）。
        // - 存活的同 ID 宽限记录同步合并共享已知宽限截止时间（R8 P0-7）。
        var keysToEvict: [EntitlementSourceKey] = []
        var updatedRecords: [EntitlementSourceKey: EntitlementRecord] = [:]
        for (key, var rec) in activeEntitlementRecords {
            let storageKey = PurchaseCache.PersistedSourceVersion(
                productID: rec.productID,
                ownershipKind: rec.key.ownershipKind,
                chainID: rec.key.chainID,
                id: rec.id,
                purchaseDate: rec.purchaseDate
            ).storageKey
            if let id = rec.id, revokedTransactionIDs.contains(id) {
                if rec.productType == .autoRenewable {
                    revokedAnySubscription = true
                    removedAnySubscription = true
                }
                keysToEvict.append(key)
                continue
            }
            if let id = rec.id, upgradedTransactionIDs.contains(id) {
                if rec.productType == .autoRenewable {
                    removedAnySubscription = true
                }
                keysToEvict.append(key)
                continue
            }
            if let wm = chainNegativeWatermarks[storageKey],
               Self.isVersionStrictlyOlder(
                   (rec.id, rec.purchaseDate, rec.expirationDate, rec.signedDate),
                   than: (wm.id, wm.purchaseDate, wm.expirationDate, wm.signedDate)
               ) {
                if rec.productType == .autoRenewable {
                    if wm.isRevocation { revokedAnySubscription = true }
                    removedAnySubscription = true
                }
                keysToEvict.append(key)
                continue
            }
            if let persisted = latestPersistedSources[storageKey] {
                if Self.isVersionStrictlyOlder(
                    (rec.id, rec.purchaseDate, rec.expirationDate, rec.signedDate),
                    than: (persisted.id, persisted.purchaseDate, persisted.expirationDate, persisted.signedDate)
                ) {
                    if rec.productType == .autoRenewable { removedAnySubscription = true }
                    keysToEvict.append(key)
                    continue
                }
                // 当原始来源分键、正式账本来源与购买集合均已确认提交完全相同的交易版本时，
                // 将本地尚未确认的同版本内存记录同步晋升为已确认状态，避免后续被另一实例排除时复活（R10 P0-3）。
                if !rec.isPersistedInSharedStore,
                   let effectiveLedger,
                   let rawEntry = rawPersistedSources[storageKey],
                   let ledgerEntry = effectiveLedger.sources[storageKey],
                   latestPersistedPurchases.contains(rec.productID),
                   rawEntry.id == rec.id,
                   ledgerEntry.id == rec.id,
                   Self.datesEqual(rawEntry.purchaseDate, rec.purchaseDate),
                   Self.datesEqual(ledgerEntry.purchaseDate, rec.purchaseDate),
                   Self.datesEqual(rawEntry.expirationDate, rec.expirationDate),
                   Self.datesEqual(ledgerEntry.expirationDate, rec.expirationDate),
                   Self.datesEqual(rawEntry.signedDate, rec.signedDate),
                   Self.datesEqual(ledgerEntry.signedDate, rec.signedDate) {
                    rec.isPersistedInSharedStore = true
                    rec.observedAtNamespaceVersion = max(rec.observedAtNamespaceVersion, latestNamespaceVersion)
                    rec.observedAtSnapshotEpoch = max(rec.observedAtSnapshotEpoch, latestEpoch)
                    updatedRecords[key] = rec
                }
                if rec.id == persisted.id && rec.provenByCurrentEntitlements {
                    let mergedWithPersisted = PurchaseCache.mergeGraceDeadline(
                        existing: PurchaseCache.GraceDeadlineRecord(
                            graceObservedAt: rec.graceObservedAt,
                            gracePeriodExpirationDate: rec.gracePeriodExpirationDate,
                            verifiedSignedDate: rec.graceVerifiedSignedDate
                        ),
                        incoming: PurchaseCache.GraceDeadlineRecord(
                            graceObservedAt: persisted.graceObservedAt,
                            gracePeriodExpirationDate: persisted.gracePeriodExpirationDate,
                            verifiedSignedDate: persisted.graceVerifiedSignedDate
                        )
                    )
                    let merged = resolvedGraceDeadline(
                        graceObservedAt: mergedWithPersisted.graceObservedAt,
                        gracePeriodExpirationDate: mergedWithPersisted.gracePeriodExpirationDate,
                        graceVerifiedSignedDate: mergedWithPersisted.verifiedSignedDate,
                        transactionID: rec.id
                    )
                    if !Self.datesEqual(rec.graceObservedAt, merged.graceObservedAt)
                        || !Self.datesEqual(rec.gracePeriodExpirationDate, merged.gracePeriodExpirationDate)
                        || !Self.datesEqual(rec.graceVerifiedSignedDate, merged.verifiedSignedDate) {
                        rec.graceObservedAt = merged.graceObservedAt
                        rec.gracePeriodExpirationDate = merged.gracePeriodExpirationDate
                        rec.graceVerifiedSignedDate = merged.verifiedSignedDate
                        updatedRecords[key] = rec
                        mutated = true
                    }
                }
            } else {
                // 共享来源交集中已不存在本来源：
                // - 已提交记录立即淘汰；
                // - 未提交记录若遭遇更新纪元、重置或同命名空间另一实例已完成更新版本提交（无论是否发生过中间读取），
                //   立即淘汰，防止被他方确认后又在分键故障完整扫描中排除的来源复活（R11 P0-3 / R8 P0-1 / P0-3）。
                if rec.isPersistedInSharedStore
                    || latestEpoch > rec.observedAtSnapshotEpoch
                    || latestNamespaceVersion > rec.observedAtNamespaceVersion {
                    if rec.productType == .autoRenewable { removedAnySubscription = true }
                    keysToEvict.append(key)
                    continue
                }
            }

            if rec.provenByCurrentEntitlements {
                let merged = resolvedGraceDeadline(
                    graceObservedAt: rec.graceObservedAt,
                    gracePeriodExpirationDate: rec.gracePeriodExpirationDate,
                    graceVerifiedSignedDate: rec.graceVerifiedSignedDate,
                    transactionID: rec.id
                )
                if isGraceDeadlineExpired(
                    graceObservedAt: merged.graceObservedAt,
                    gracePeriodExpirationDate: merged.gracePeriodExpirationDate,
                    now: now
                ) {
                    if rec.productType == .autoRenewable { removedAnySubscription = true }
                    keysToEvict.append(key)
                    continue
                }
            }
        }
        for (key, rec) in updatedRecords {
            activeEntitlementRecords[key] = rec
        }
        for key in keysToEvict {
            activeEntitlementRecords.removeValue(forKey: key)
            mutated = true
        }

        // 3) 逐来源同步离线订阅来源与商品集合；同时在共享版本推进时吸收另一实例新交付的独立来源（R6 P1-5）。
        var updatedOfflineSources: Set<String> = []
        for storageKey in offlineCachedSources {
            guard let entry = latestPersistedSources[storageKey] else { continue }
            if let id = entry.id, revokedTransactionIDs.contains(id) {
                if subscriptionProductIDSet.contains(entry.productID) {
                    revokedAnySubscription = true
                    removedAnySubscription = true
                }
                continue
            }
            if !latestPersistedPurchases.contains(entry.productID) {
                if subscriptionProductIDSet.contains(entry.productID) { removedAnySubscription = true }
                continue
            }
            if isPersistedSourceGraceExpired(entry, now: now) {
                if subscriptionProductIDSet.contains(entry.productID) { removedAnySubscription = true }
                continue
            }
            updatedOfflineSources.insert(storageKey)
        }
        if hasNewerNamespaceVersion || hasNamespaceReset {
            let activeStorageKeys = Set(activeEntitlementRecords.values.map { rec in
                PurchaseCache.PersistedSourceVersion(
                    productID: rec.productID,
                    ownershipKind: rec.key.ownershipKind,
                    chainID: rec.key.chainID,
                    id: rec.id,
                    purchaseDate: rec.purchaseDate
                ).storageKey
            })
            for (storageKey, entry) in latestPersistedSources {
                guard subscriptionProductIDSet.contains(entry.productID),
                      latestPersistedPurchases.contains(entry.productID),
                      !activeStorageKeys.contains(storageKey) else { continue }
                if let id = entry.id, revokedTransactionIDs.contains(id) { continue }
                if isPersistedSourceGraceExpired(entry, now: now) { continue }
                updatedOfflineSources.insert(storageKey)
            }
        }
        if updatedOfflineSources != offlineCachedSources {
            offlineCachedSources = updatedOfflineSources
            mutated = true
        }

        var updatedOfflineSubs: Set<String> = []
        for storageKey in offlineCachedSources {
            if let entry = latestPersistedSources[storageKey], subscriptionProductIDSet.contains(entry.productID) {
                updatedOfflineSubs.insert(entry.productID)
            }
        }
        for productID in offlineCachedSubscriptionIDs where !updatedOfflineSubs.contains(productID) {
            let productSources = latestPersistedSources.filter { $0.value.productID == productID }
            if !productSources.isEmpty {
                if evaluatePersistedProductStatus(productID, persistedSources: latestPersistedSources, now: now).isRevoked {
                    revokedAnySubscription = true
                }
                removedAnySubscription = true
            } else {
                let status = evaluatePersistedProductStatus(productID, persistedSources: latestPersistedSources, now: now)
                if status.isRevoked {
                    revokedAnySubscription = true
                    removedAnySubscription = true
                    continue
                }
                if status.isGraceExpired || !latestPersistedPurchases.contains(productID) {
                    removedAnySubscription = true
                    continue
                }
                updatedOfflineSubs.insert(productID)
            }
        }
        if updatedOfflineSubs != offlineCachedSubscriptionIDs {
            offlineCachedSubscriptionIDs = updatedOfflineSubs
            mutated = true
        }

        let currentLifetime = hasNamespaceReset ? Set<String>() : lifetimePurchases(from: purchasedProductIDs)
        var remainingLifetime = currentLifetime
        let hasActiveInMemoryLifetime = activeEntitlementRecords.values.contains { $0.productType == .nonConsumable }
        // 检测到跨实例重置后仅清空本实例旧内存状态，随后依据当前已确认共享账本判定终身权限，
        // 绝不得用历史重置事实否决重置之后其他实例新提交的合法终身购买（R10 P0-5 / R10 P0-4）。
        let explicitLifetimeDenied = isPostResetStaleOrMissingLedger || isExplicitLifetimeDenied(
            ledger: effectiveLedger,
            hasNewerEpoch: hasNewerEpoch,
            latestPersistedPurchases: latestPersistedPurchases
        )
        if !hasActiveInMemoryLifetime && !currentLifetime.isEmpty {
            if explicitLifetimeDenied {
                remainingLifetime.removeAll()
            } else {
                remainingLifetime = currentLifetime.filter { productID in
                    !evaluatePersistedProductStatus(productID, persistedSources: latestPersistedSources, now: now).isRevoked
                }
            }
        }
        // 吸收同命名空间另一实例新提交（含跨实例重置后新购买）的独立终身授权（R10 P0-5 / R6 P1-5）。
        if (hasNewerNamespaceVersion || hasNamespaceReset) && !explicitLifetimeDenied {
            let sharedLifetimes = lifetimePurchases(from: latestPersistedPurchases).filter { productID in
                !evaluatePersistedProductStatus(productID, persistedSources: latestPersistedSources, now: now).isRevoked
            }
            remainingLifetime.formUnion(sharedLifetimes)
        }
        if remainingLifetime != currentLifetime {
            mutated = true
        }

        if hasNewerEpoch { localSnapshotEpoch = latestEpoch }
        if hasNewerNamespaceVersion { localNamespaceVersion = latestNamespaceVersion }
        if currentResetGeneration > localNamespaceResetGeneration { localNamespaceResetGeneration = currentResetGeneration }

        // 依据当前有效订阅来源、撤销解除记录及尚存墓碑推导组状态：
        // 无论是同 ID 合法解除墓碑，还是另一实例已交付全新的未撤销有效订阅（如复购新 ID 889），
        // 均立即退出残留的 .revoked 组状态，保证存活实例与新实例结论一致（R11 P1-3 / R10 P1-1）。
        if subscriptionGroupStatus == .revoked {
            let hasLiveActiveSub = activeEntitlementRecords.values.contains { rec in
                rec.productType == .autoRenewable
                    && !isRecordExpired(rec, now: now)
                    && (rec.id.map { !revokedTransactionIDs.contains($0) && !upgradedTransactionIDs.contains($0) } ?? true)
            }
            let hasValidUnrevokedOfflineSub = offlineCachedSources.contains { storageKey in
                guard let entry = latestPersistedSources[storageKey],
                      subscriptionProductIDSet.contains(entry.productID),
                      !isPersistedSourceGraceExpired(entry, now: now) else { return false }
                if let id = entry.id {
                    guard !revokedTransactionIDs.contains(id), !upgradedTransactionIDs.contains(id) else { return false }
                    if let revDate = revokedReversals[id], let signed = entry.signedDate {
                        return signed.timeIntervalSince1970 >= revDate.timeIntervalSince1970 - Self.dateOrderingEpsilon
                    }
                    return true
                }
                return reversedAnySubscriptionTombstone
            }
            if hasLiveActiveSub
                || hasValidUnrevokedOfflineSub
                || (reversedAnySubscriptionTombstone && !offlineCachedSubscriptionIDs.isEmpty) {
                subscriptionGroupStatus = hasLiveActiveSub ? .subscribed : .expired
                renewalInfoVerified = false
                entitlementWillAutoRenew = true
                renewalMetadataSourceKey = nil
                renewalMetadataTransactionID = nil
                renewalMetadataSignedDate = nil
                mutated = true
            }
        }

        if mutated {
            recomputeDerivedSubscriptionFields(now: now)
            let activeProductIDs = Set(activeEntitlementRecords.values.compactMap { rec -> String? in
                isRecordExpired(rec, now: now) ? nil : rec.productID
            })
            purchasedProductIDs = activeProductIDs.union(offlineCachedSubscriptionIDs).union(remainingLifetime)
            zeroPriceLifetimeProductIDs.formIntersection(activeZeroPriceLifetimeProductIDs(from: activeEntitlementRecords, now: now))
            reconcileDerivedGroupStatusAfterMutation(
                revokedAnySubscription: revokedAnySubscription,
                removedAnySubscription: removedAnySubscription
            )
            if !entitlementHasActiveSubscription && offlineCachedSubscriptionIDs.isEmpty && removedAnySubscription && !hasNamespaceReset {
                // 宽限自然到期或跨实例移除最后一个有效订阅时同步清理订阅验证时间（R6 P1-7）。
                purchaseCache.setLastValidationTime(nil)
            }
            // 共享同步实际删除或更新记录后同步重算并保存 userStatus，防止宽限自然到期后 userStatus 残留（R7 P1-7）。
            let facts = EntitlementFacts(
                hasActiveSubscription: entitlementHasActiveSubscription,
                hasLifetime: !remainingLifetime.isEmpty,
                isTrial: entitlementIsTrial,
                willAutoRenew: resolvedWillAutoRenew(hasActiveSubscription: entitlementHasActiveSubscription),
                hadSubscriptionHistory: hadSubscriptionHistory(),
                renewalState: subscriptionGroupStatus,
                hasOfflineEvidence: hasOfflineEvidence()
            )
            userStatus = EntitlementStateResolver.userStatus(from: facts)
            saveCachedUserStatus()
        }
    }

    /// 计算单条持久化订阅来源自身的离线宽限剩余时长（独立于全局旧验证时间，采用单调时钟与防回拨保护，R11 P1-4）。
    private func sourceOwnOfflineProtection(
        storageKey: String,
        entry: PurchaseCache.PersistedSourceVersion,
        now: Date
    ) -> (isProtected: Bool, remainingTime: TimeInterval?) {
        guard let verifiedAt = entry.lastVerifiedAt,
              config.maxOfflineGracePeriod.isFinite,
              config.maxOfflineGracePeriod > 0 else {
            return (false, nil)
        }
        let elapsed = now.timeIntervalSince(verifiedAt)
        guard elapsed >= 0, elapsed < config.maxOfflineGracePeriod else {
            return (false, nil)
        }
        let wallRemaining = config.maxOfflineGracePeriod - elapsed
        return NamespaceMonotonicClockStore.shared.evaluate(
            key: config.lastValidationKey + ".src." + storageKey,
            validationEpoch: verifiedAt.timeIntervalSince1970,
            wallRemaining: wallRemaining
        )
    }

    /// 核验全局缓存离线保护状态并结合账本内 `lastSubscriptionValidationTime` 做 fail-closed 约束，
    /// 同时聚合当前未过期、未撤销独立订阅来源自身的 `lastVerifiedAt` 保护窗口（R11 P1-4 / R8 P0-6 / R7 P1-5）。
    private func globalOfflineProtectionStatus(
        ledger: PurchaseCache.EntitlementLedger?,
        now: Date
    ) -> (isProtected: Bool, remainingTime: TimeInterval?) {
        let base = purchaseCache.getOfflineProtectionStatus(maxGracePeriod: config.maxOfflineGracePeriod)
        guard base.isProtected else { return base }
        guard let ledger else { return base }
        guard let ledgerVal = ledger.lastSubscriptionValidationTime else {
            return (false, nil)
        }
        guard config.maxOfflineGracePeriod.isFinite, config.maxOfflineGracePeriod > 0 else {
            return (false, nil)
        }
        let elapsed = now.timeIntervalSince(ledgerVal)
        guard elapsed >= 0, elapsed < config.maxOfflineGracePeriod else {
            return (false, nil)
        }
        let ledgerRemaining = config.maxOfflineGracePeriod - elapsed
        let effectiveRemaining = base.remainingTime.map { min($0, ledgerRemaining) } ?? ledgerRemaining
        return effectiveRemaining > 0 ? (true, effectiveRemaining) : (false, nil)
    }

    private func effectiveOfflineProtectionStatus(
        ledger: PurchaseCache.EntitlementLedger?,
        now: Date
    ) -> (isProtected: Bool, remainingTime: TimeInterval?) {
        let global = globalOfflineProtectionStatus(ledger: ledger, now: now)
        var bestRemaining: TimeInterval? = global.isProtected ? global.remainingTime : nil
        // 仅采信已确认落盘于原子账本且与原始来源交集一致的独立来源验证时间，绝不采信未提交的原始分键（R11 P1-4 / R8 P0-6）。
        let confirmedSources = ledger?.sources ?? [:]
        for (storageKey, entry) in persistedSourceVersions {
            guard subscriptionProductIDSet.contains(entry.productID) else { continue }
            guard let ledgerEntry = confirmedSources[storageKey], ledgerEntry.lastVerifiedAt != nil else { continue }
            if let id = entry.id, revokedTransactionIDs.contains(id) || upgradedTransactionIDs.contains(id) { continue }
            if isPersistedSourceGraceExpired(entry, now: now) { continue }
            let srcStatus = sourceOwnOfflineProtection(storageKey: storageKey, entry: ledgerEntry, now: now)
            if srcStatus.isProtected, let rem = srcStatus.remainingTime {
                bestRemaining = bestRemaining.map { max($0, rem) } ?? rem
            }
        }
        if let bestRemaining, bestRemaining > 0 {
            return (true, bestRemaining)
        }
        return (false, nil)
    }

    /// 统一冷启动与离线恢复阶段的有效撤销墓碑收敛（与共享同步使用一致的解除签名归并规则，R11 P1-3B）。
    private func loadEffectiveRevokedAndUpgradedFromDurability() {
        revokedReversals = durability.getRevokedReversals()
        let rawRevokedIDs = durability.getRevokedTransactionIDs()
        let rawRevokedMeta = durability.getRevokedTransactionMeta()
        var effectiveRevokedIDs: Set<UInt64> = []
        var effectiveRevokedMeta: [UInt64: PurchaseCache.RevokedTransactionMeta] = [:]
        for id in rawRevokedIDs {
            if let revDate = revokedReversals[id] {
                let metaSigned = rawRevokedMeta[id]?.signedDate
                if metaSigned == nil || metaSigned!.timeIntervalSince1970 <= revDate.timeIntervalSince1970 + Self.dateOrderingEpsilon {
                    continue
                }
            }
            effectiveRevokedIDs.insert(id)
        }
        for (id, meta) in rawRevokedMeta {
            if let revDate = revokedReversals[id],
               (meta.signedDate == nil || meta.signedDate!.timeIntervalSince1970 <= revDate.timeIntervalSince1970 + Self.dateOrderingEpsilon) {
                continue
            }
            effectiveRevokedMeta[id] = meta
        }
        revokedTransactionIDs = effectiveRevokedIDs
        revokedTransactionMeta = effectiveRevokedMeta

        var effectiveWMs: [String: PurchaseCache.ChainNegativeWatermark] = [:]
        for (key, wm) in durability.getChainNegativeWatermarks() {
            if wm.isRevocation, let wmID = wm.id, let revDate = revokedReversals[wmID],
               (wm.signedDate == nil || wm.signedDate!.timeIntervalSince1970 <= revDate.timeIntervalSince1970 + Self.dateOrderingEpsilon) {
                continue
            }
            effectiveWMs[key] = wm
        }
        chainNegativeWatermarks = effectiveWMs
        upgradedTransactionIDs = durability.getUpgradedTransactionIDs()
        upgradedTransactionIDs.formUnion(chainNegativeWatermarks.values.compactMap { $0.isUpgraded ? $0.id : nil })
    }

    private func restoreStateFromCache() {
        let now = Date()
        loadEffectiveRevokedAndUpgradedFromDurability()
        persistedSourceVersions = durability.getActiveSourceVersions()
        knownGraceDeadlines = durability.getKnownGraceDeadlines()
        let rawResetGen = durability.getRawResetGeneration()
        localSnapshotEpoch = durability.getSnapshotEpoch()
        localNamespaceVersion = durability.getNamespaceVersion()
        localNamespaceResetGeneration = NamespaceResetRegistry.shared.generation(for: config.namespace)
        let rawLedger = durability.getEntitlementLedger()
        // 仅依据独立显式重置代次判定重置后残留/缺失账本，不将普通提交版本滞后误判为重置（R11 P0-5 / R10 P0-4）。
        let isPostResetStaleOrMissingLedger = rawResetGen > 0
            && (rawLedger == nil || rawResetGen > rawLedger!.resetGeneration)
        let ledger: PurchaseCache.EntitlementLedger? = isPostResetStaleOrMissingLedger ? nil : rawLedger
        if isPostResetStaleOrMissingLedger {
            persistedSourceVersions = [:]
        }

        var rawCached = isPostResetStaleOrMissingLedger
            ? Set<String>()
            : purchaseCache.getLastValidPurchases().intersection(catalog.allProductIDs)
        // 单键原子账本提供 fail-closed 约束：若完整快照半写入导致旧键残留，交集确保重启仍拒绝（R5 P0-2 / R8 P1-3）。
        if let ledger {
            rawCached.formIntersection(Set(ledger.purchases))
        }
        let explicitLifetimeDenied = isPostResetStaleOrMissingLedger || isExplicitLifetimeDenied(
            ledger: ledger,
            hasNewerEpoch: false,
            latestPersistedPurchases: rawCached
        )
        let hasExplicitLifetimeDecision = isPostResetStaleOrMissingLedger
            || durability.hasExplicitLifetimeDecision
            || (ledger?.hasExplicitLifetimeDecision ?? false)
        var persistedLifetimeFlag = purchaseCache.hasLifetimeEntitlement()
        if !durability.isConcretePurchaseCache,
           let ledger,
           ledger.hasExplicitLifetimeDecision && ledger.hasLifetime,
           !lifetimePurchases(from: rawCached).isEmpty {
            // 自定义缓存采用协议默认 hasLifetimeEntitlement() == false 时，依据附属账本与当前购买集合恢复有效买断（R8 P1-3）。
            persistedLifetimeFlag = true
        }
        if explicitLifetimeDenied {
            persistedLifetimeFlag = false
        }

        // 按独立来源 + 撤销元数据 + 孤立撤销 ID + 宽限截止时间判定每个商品状态（R5 P0-1 / P0-3 / P1-1 / P1-5）。
        var candidateProducts = rawCached
        if persistedLifetimeFlag {
            candidateProducts.formUnion(lifetimeProductIDSet)
        }
        var revokedProductsFromPersisted: Set<String> = []
        var graceExpiredProductsFromPersisted: Set<String> = []
        for productID in candidateProducts {
            let status = evaluatePersistedProductStatus(productID, persistedSources: persistedSourceVersions, now: now)
            if status.isRevoked {
                revokedProductsFromPersisted.insert(productID)
            } else if status.isGraceExpired {
                graceExpiredProductsFromPersisted.insert(productID)
            }
        }

        var sanitizedCached = rawCached
            .subtracting(revokedProductsFromPersisted)
            .subtracting(graceExpiredProductsFromPersisted)
        if !revokedProductsFromPersisted.isDisjoint(with: lifetimeProductIDSet) {
            persistedLifetimeFlag = false
            purchaseCache.setLifetimeEntitlement(false)
        }
        if explicitLifetimeDenied {
            sanitizedCached.subtract(lifetimeProductIDSet)
        }
        if sanitizedCached != purchaseCache.getLastValidPurchases().intersection(catalog.allProductIDs) {
            purchaseCache.setLastValidPurchases(sanitizedCached)
            if subscriptionPurchases(from: sanitizedCached).isEmpty {
                purchaseCache.setLastValidationTime(nil)
            }
        }

        let cachedLifetimePurchases = lifetimePurchases(from: sanitizedCached)
        let cachedSubscriptionPurchases = subscriptionPurchases(from: sanitizedCached)
        let globalProtection = globalOfflineProtectionStatus(ledger: ledger, now: now)
        let protection = effectiveOfflineProtectionStatus(ledger: ledger, now: now)

        let allowLifetimeSeeding = !hasExplicitLifetimeDecision && revokedProductsFromPersisted.isDisjoint(with: lifetimeProductIDSet)
        seedDurableEvidence(from: sanitizedCached, allowLifetimeSeeding: allowLifetimeSeeding)

        let hasDurableLifetimeFlag = persistedLifetimeFlag || (allowLifetimeSeeding && purchaseCache.hasLifetimeEntitlement())

        // 逐来源按其独立验证时间（或全局保护）筛选真正仍在离线宽限内的订阅来源，
        // 避免新交付的年订阅被旧过期月订阅拖垮，也绝不延长旧离线月订阅（R11 P1-4）。
        let liveOfflineSources = Set(persistedSourceVersions.compactMap { storageKey, entry -> String? in
            guard cachedSubscriptionPurchases.contains(entry.productID) else { return nil }
            if let id = entry.id, revokedTransactionIDs.contains(id) || upgradedTransactionIDs.contains(id) { return nil }
            if isPersistedSourceGraceExpired(entry, now: now) { return nil }
            let srcProtected = sourceOwnOfflineProtection(storageKey: storageKey, entry: entry, now: now).isProtected
            guard srcProtected || globalProtection.isProtected else { return nil }
            return storageKey
        })
        let protectedSubProductIDsFromSources = Set(liveOfflineSources.compactMap { persistedSourceVersions[$0]?.productID })
        let legacyUnmappedSubs = cachedSubscriptionPurchases.filter { productID in
            globalProtection.isProtected && !persistedSourceVersions.values.contains(where: { $0.productID == productID })
        }
        let effectiveOfflineSubs = protectedSubProductIDsFromSources.union(legacyUnmappedSubs)
        let effectiveRestoredCached = cachedLifetimePurchases.union(effectiveOfflineSubs)

        if !effectiveRestoredCached.isEmpty && protection.isProtected {
            let restored = hasDurableLifetimeFlag ? effectiveRestoredCached.union(lifetimeProductIDSet) : effectiveRestoredCached
            purchasedProductIDs = restored
            offlineCachedSubscriptionIDs = effectiveOfflineSubs
            offlineCachedSources = liveOfflineSources
            if !cachedLifetimePurchases.isEmpty || hasDurableLifetimeFlag {
                userStatus = .activeSubscriber
            } else if let cachedStatus = purchaseCache.getCachedUserStatus() {
                userStatus = cachedStatus
            } else {
                userStatus = purchaseCache.inferUserStatusFromPurchases()
            }
            saveCachedUserStatus()
        } else if hasDurableLifetimeFlag || (allowLifetimeSeeding && !cachedLifetimePurchases.isEmpty) {
            let lifetimeIDs = cachedLifetimePurchases.isEmpty ? lifetimeProductIDSet : cachedLifetimePurchases
            purchasedProductIDs = lifetimeIDs
            offlineCachedSubscriptionIDs = []
            offlineCachedSources = []
            purchaseCache.setLastValidPurchases(lifetimeIDs)
            purchaseCache.setLifetimeEntitlement(true)
            userStatus = .activeSubscriber
            saveCachedUserStatus()
        } else if !protection.isProtected && !sanitizedCached.isEmpty {
            let hadHistory = hadSubscriptionHistory()
            purchaseCache.clearVolatileCache()
            purchasedProductIDs = []
            offlineCachedSubscriptionIDs = []
            offlineCachedSources = []
            userStatus = hadHistory ? .expiredSubscriber : .newUser
            saveCachedUserStatus()
        } else {
            let cachedStatus = purchaseCache.getCachedUserStatus()
            let hadHistory = hadSubscriptionHistory()
                || cachedStatus == .expiredSubscriber
                || cachedStatus == .cancelledSubscriber
            purchasedProductIDs = []
            offlineCachedSubscriptionIDs = []
            offlineCachedSources = []
            userStatus = hadHistory ? .expiredSubscriber : .newUser
        }
    }

    /// 用显式 catalog 把缓存的当前购买 ID 拆分为订阅 ID 与终身 ID，并播种进可持久的
    /// 订阅历史与终身证据。仅累加、不覆盖；空集合为 no-op。
    private func seedDurableEvidence(from cachedPurchases: Set<String>, allowLifetimeSeeding: Bool = true) {
        guard !cachedPurchases.isEmpty else { return }
        let subscriptionIDs = subscriptionPurchases(from: cachedPurchases)
        if !subscriptionIDs.isEmpty {
            purchaseCache.recordSubscriptionHistory(subscriptionIDs)
        }
        if allowLifetimeSeeding {
            let lifetimeIDs = lifetimePurchases(from: cachedPurchases)
            if !lifetimeIDs.isEmpty {
                purchaseCache.setLifetimeEntitlement(true)
            }
        }
    }

    func clearLoginCooldown() { lastLoginRejectionTime = nil }

    /// 回到前台时重新解析权益。**不调用 `AppStore.sync()`**，与系统通知共用同一套弱引用与替代跟随生产路径（R6 P1-8 / P2-4）。
    func handleAppWillEnterForeground() async {
        await Self.handleForegroundNotificationWithoutRetainingOwner(ownerRef: WeakManagerRef(self))
    }

    /// 供系统通知观察者与析构回归测试共用的非强持有前台刷新入口（R6 P2-1 / P2-4）。
    nonisolated static func triggerForegroundRefreshTask(for manager: StoreKitManager) -> Task<Void, Never> {
        let ownerRef = WeakManagerRef(manager)
        return Task {
            await Self.handleForegroundNotificationWithoutRetainingOwner(ownerRef: ownerRef)
        }
    }

    /// 前台系统通知与测试共用的弱引用执行路径：等待权益流与元数据刷新期间绝不强持有 manager，
    /// 且在扫描被并发变更替代时完整跟随新扫描（R6 P1-8 / P2-1 / P2-4）。
    private nonisolated static func handleForegroundNotificationWithoutRetainingOwner(
        ownerRef: WeakManagerRef
    ) async {
        let entryResetEpoch: Int? = await MainActor.run {
            guard let owner = ownerRef.value, !Task.isCancelled else { return nil }
            guard owner.purchaseCache.shouldCheckOnForeground() else { return nil }
            if let lastValidation = owner.lastValidationTime {
                let elapsed = Date().timeIntervalSince(lastValidation)
                if elapsed >= 0 && elapsed < owner.config.foregroundRefundCheckInterval { return nil }
            }
            owner.lastForegroundCheckTime = Date()
            return owner.resetEpoch
        }
        guard let entryResetEpoch, !Task.isCancelled else { return }
        do {
            try await Self.runSharedRefreshFollowingSupersede(
                ownerRef: ownerRef,
                forceRestart: false,
                entryResetEpoch: entryResetEpoch
            )
        } catch is CancellationError {
            return
        } catch StoreError.failedVerification {
            return
        } catch is PersistenceError {
            return
        } catch {
            await MainActor.run {
                guard let owner = ownerRef.value, !Task.isCancelled, owner.resetEpoch == entryResetEpoch else { return }
                owner.applyOfflineValidationSynchronously()
            }
        }
        guard !Task.isCancelled else { return }
        await Self.refreshMetadataWithoutRetainingOwner(
            ownerRef: ownerRef,
            expectedResetEpoch: entryResetEpoch,
            expectedGeneration: nil,
            expectedRevision: nil,
            recalculateStatus: true,
            optimizeOffer: true
        )
    }

    // MARK: - Products Loading

    private func acquireOrStartProductsLoadFlight(
        forceRefresh: Bool,
        entryResetEpoch: Int,
        waiterID: UUID
    ) -> ProductsLoadFlight {
        if forceRefresh, let existing = activeProductsLoad {
            productsLoadGeneration += 1
            existing.cancelUnderlying()
            activeProductsLoad = nil
            lifecycle.setProductsLoadCancel(nil)
        }

        if let existing = activeProductsLoad,
           existing.resetEpoch == entryResetEpoch,
           existing.registerWaiter(waiterID) {
            return existing
        }

        productsLoadGeneration += 1
        let generation = productsLoadGeneration
        let ids = Set(catalog.allProductIDs.filter { !$0.isEmpty })
        let service = storeKitService
        let task = Task<[Product], Error> {
            try await service.fetchProducts(for: ids)
        }
        let created = ProductsLoadFlight(generation: generation, resetEpoch: entryResetEpoch, task: task)
        _ = created.registerWaiter(waiterID)
        activeProductsLoad = created
        lifecycle.setProductsLoadCancel { created.cancelUnderlying() }
        return created
    }

    private func loadProducts(forceRefresh: Bool = false) async throws {
        try Task.checkCancellation()
        if !forceRefresh && !products.isEmpty { return }

        let entryResetEpoch = resetEpoch
        let waiterID = UUID()
        let flight = acquireOrStartProductsLoadFlight(
            forceRefresh: forceRefresh,
            entryResetEpoch: entryResetEpoch,
            waiterID: waiterID
        )

        do {
            let fetched = try await flight.awaitResult(waiterID: waiterID)
            flight.unregisterWaiter(waiterID, cancelIfEmpty: false)
            try Task.checkCancellation()
            try await applyLoadedProducts(fetched, flight: flight)
        } catch {
            flight.unregisterWaiter(waiterID, cancelIfEmpty: false)
            if activeProductsLoad?.generation == flight.generation && flight.isTerminated {
                activeProductsLoad = nil
                lifecycle.setProductsLoadCancel(nil)
            }
            if error is CancellationError { throw CancellationError() }
            if error is PurchaseCatalogError { throw StoreError.productNotFound }
            throw error
        }
    }

    /// 同步校验并原子发布已加载商品；返回 `true` 表示本次实际认领并发布了商品列表、需要继续异步刷新组状态与报价资格（R6 P2-1）。
    private func applyLoadedProductsSynchronously(
        _ loadedProducts: [Product],
        flight: ProductsLoadFlight
    ) throws -> Bool {
        guard flight.generation == productsLoadGeneration, flight.resetEpoch == resetEpoch else {
            throw CancellationError()
        }
        if flight.applied {
            return false
        }

        // 先在局部变量完成可抛错的 catalog 映射与类型校验，再原子认领唯一发布权，
        // 避免首个等待者校验抛错却已将 flight 标记为已应用导致后续等待者静默吞错（R6 P2-1）。
        let subscriptionProductIDs = Set(loadedProducts.filter { $0.type == .autoRenewable }.map(\.id))
        let lifetimeProductIDs = Set(loadedProducts.filter { $0.type == .nonConsumable }.map(\.id))
        let newAvailableSubscriptions = try catalog.availableSubscriptions(in: subscriptionProductIDs)
        let newAvailableLifetimePurchases = try catalog.availableLifetimePurchases(in: lifetimeProductIDs)

        guard flight.tryClaimApply() else {
            return false
        }

        if activeProductsLoad?.generation == flight.generation {
            activeProductsLoad = nil
            lifecycle.setProductsLoadCancel(nil)
        }

        products = loadedProducts
        availableSubscriptions = newAvailableSubscriptions
        availableLifetimePurchases = newAvailableLifetimePurchases
        return true
    }

    private func applyLoadedProducts(
        _ loadedProducts: [Product],
        flight: ProductsLoadFlight
    ) async throws {
        guard try applyLoadedProductsSynchronously(
            loadedProducts,
            flight: flight
        ) else {
            return
        }

        let generation = flight.generation
        let entryResetEpoch = flight.resetEpoch

        // 仅在真实载入到商品时刷新组状态，避免空商品列表把离线宽限态冲掉（P2-13）。
        if !loadedProducts.isEmpty {
            let revisionBeforeStatus = entitlementRevision
            await updateSubscriptionGroupStatus(expectedGeneration: generation, expectedResetEpoch: entryResetEpoch)
            guard !Task.isCancelled,
                  generation == productsLoadGeneration,
                  entryResetEpoch == resetEpoch else { return }
            if revisionBeforeStatus == entitlementRevision, hasAuthoritativeOrActiveState() {
                calculateUserStatusFromPurchases()
            }
        }

        await updateOfferEligibility(expectedGeneration: generation, expectedResetEpoch: entryResetEpoch)
        guard !Task.isCancelled,
              generation == productsLoadGeneration,
              entryResetEpoch == resetEpoch else { return }
        loadPromotionalOffers()
    }

    private func hasAuthoritativeOrActiveState() -> Bool {
        entitlementHasActiveSubscription || hasDurableLifetime() || subscriptionGroupStatus == .revoked || offlineCachedSubscriptionIDs.isEmpty
    }

    private func loadPromotionalOffers() {
        guard promotionalOfferSigner != nil else {
            eligiblePromotionalOffers = []
            return
        }
        var collected: [Product.SubscriptionOffer] = []
        for product in products where product.type == .autoRenewable {
            if let subscription = product.subscription {
                collected.append(contentsOf: subscription.promotionalOffers)
            }
        }
        eligiblePromotionalOffers = collected
    }

    // MARK: - Transaction Listener

    private func listenForTransactions() -> Task<Void, Never> {
        let updates = storeKitService.transactionUpdates()
        return Task { [weak self] in
            for await result in updates {
                guard let self else { return }
                await self.processTransactionUpdate(result)
            }
        }
    }

    private func processTransactionUpdate(_ result: VerificationResult<Transaction>) async {
        do {
            try await deliverTransaction(result.mapEntitlement()) {
                if case .verified(let transaction) = result { await transaction.finish() }
            }
        } catch {
            storeLog.error("Transaction not delivered; left unfinished: \(String(describing: error), privacy: .public)")
        }
    }

    private func listenForSubscriptionStatusChanges() -> Task<Void, Never> {
        let changes = storeKitService.subscriptionStatusChanges()
        let ownerRef = WeakManagerRef(self)
        return Task {
            for await _ in changes {
                guard !Task.isCancelled else { return }
                let entryResetEpoch: Int? = await MainActor.run {
                    guard let owner = ownerRef.value, !Task.isCancelled else { return nil }
                    return owner.resetEpoch
                }
                guard let entryResetEpoch else { return }
                do {
                    // 订阅到期、退回账单重试等状态变化未必产生新交易；强制重启一次新的无交互快照扫描，
                    // 避免复用状态变更前已发起的旧扫描，且绝不调用 AppStore.sync()。
                    try await Self.runSharedRefreshFollowingSupersede(
                        ownerRef: ownerRef,
                        forceRestart: true,
                        entryResetEpoch: entryResetEpoch
                    )
                } catch is CancellationError {
                    if Task.isCancelled { return }
                    continue
                } catch {
                    storeLog.info("Subscription status refresh did not complete: \(String(describing: error), privacy: .public)")
                    continue
                }
                guard !Task.isCancelled else { return }
                await Self.refreshMetadataWithoutRetainingOwner(
                    ownerRef: ownerRef,
                    expectedResetEpoch: entryResetEpoch,
                    expectedGeneration: nil,
                    expectedRevision: nil,
                    recalculateStatus: true,
                    optimizeOffer: true
                )
            }
        }
    }

    // The same delivery boundary is used by purchases and Transaction.updates.
    // Finish only after the verified entitlement has been persisted and published.
    func deliverTransaction(
        _ result: Result<EntitlementTransaction, Error>,
        finish: () async -> Void
    ) async throws {
        let entitlement = try result.get()
        guard supports(entitlement) else { throw StoreError.productNotFound }
        let outcome = try applyEntitlements([entitlement], complete: false, currentSnapshot: false)
        await finish()
        if outcome.appliedRevocation, let revoked = entitlement.revocationDate {
            if let id = entitlement.id {
                notifiedRefundedTransactionIDs.insert(id)
            }
            NotificationCenter.default.post(name: .purchaseRefunded, object: self, userInfo: [
                "productID": entitlement.productID, "revocationDate": revoked,
                "revocationReason": entitlement.transaction?.revocationReason?.rawValue ?? "unknown"
            ])
        }
        // 非交付必需的元数据查询改为可合并、不阻塞交易监听的后台刷新（P1-14），
        // 避免缓慢的 subscription.status 查询堵住后续退款交易。
        if outcome.didMutate && (!products.isEmpty || testGroupStatusFetcherOverride != nil) {
            schedulePostDeliveryMetadataRefresh()
        }
    }

    private func schedulePostDeliveryMetadataRefresh() {
        let expectedRevision = entitlementRevision
        let expectedResetEpoch = resetEpoch
        let expectedGeneration = productsLoadGeneration
        let ownerRef = WeakManagerRef(self)
        let task = Task {
            await Self.refreshMetadataWithoutRetainingOwner(
                ownerRef: ownerRef,
                expectedResetEpoch: expectedResetEpoch,
                expectedGeneration: expectedGeneration,
                expectedRevision: expectedRevision,
                recalculateStatus: false,
                optimizeOffer: true
            )
        }
        lifecycle.setPostDeliveryRefreshTask(task)
    }

    /// 供生产后台刷新与显式查询共用的逐组状态拉取器（单一循环，生产与测试共用同一消费路径）：
    /// 每完成一个订阅组立即消费该组中的授权影响证据（退款、已验证过期与宽限截止时间），
    /// 并累加本查询自身引起的 revision 增量，避免组 1 退款导致组 2 过期状态被跳过（R9 P0-1 / P2-1 / R8 P0-5）。
    private nonisolated static func fetchAllGroupStatusResults(
        ownerRef: WeakManagerRef,
        expectedResetEpoch: Int,
        expectedResetRegistryGeneration: UInt64,
        subscriptions: [Product.SubscriptionInfo],
        allowedProductIDs: Set<String>,
        testGroupsOverride: [String]?,
        testFetcherOverride: (@Sendable (String) async throws -> GroupStatusFetchResult)?
    ) async throws -> (result: GroupStatusFetchResult, selfRevisionBumps: Int) {
        let groupFetchers: [@Sendable () async throws -> GroupStatusFetchResult]
        if let testFetcherOverride {
            let groupIDs = testGroupsOverride ?? ["default"]
            groupFetchers = groupIDs.map { groupID in
                {
                    let raw = try await testFetcherOverride(groupID)
                    let filtered = raw.snapshots.filter { allowedProductIDs.contains($0.productID) }
                    return GroupStatusFetchResult(snapshots: filtered, winBackOfferIDs: raw.winBackOfferIDs)
                }
            }
        } else {
            groupFetchers = subscriptions.map { sub in
                {
                    let statuses = try await sub.status
                    return Self.extractGroupStatusResult(from: statuses, allowedProductIDs: allowedProductIDs)
                }
            }
        }

        guard !groupFetchers.isEmpty else {
            return (GroupStatusFetchResult(snapshots: [], winBackOfferIDs: []), 0)
        }

        var allSnapshots: [VerifiedSubscriptionStatusSnapshot] = []
        var allWinBackIDs: [String] = []
        var anySucceeded = false
        var lastError: Error?
        var selfRevisionBumps = 0

        for fetchGroup in groupFetchers {
            do {
                let groupResult = try await fetchGroup()
                anySucceeded = true
                allSnapshots.append(contentsOf: groupResult.snapshots)
                for id in groupResult.winBackOfferIDs where !allWinBackIDs.contains(id) {
                    allWinBackIDs.append(id)
                }
                let authSnapshots = Self.extractAuthorizationEvidenceSnapshots(from: groupResult.snapshots)
                if !authSnapshots.isEmpty {
                    let delta: Int = await MainActor.run {
                        guard let owner = ownerRef.value else { return 0 }
                        let resetMatches = owner.resetEpoch == expectedResetEpoch
                            && NamespaceResetRegistry.shared.generation(for: owner.config.namespace) == expectedResetRegistryGeneration
                        if resetMatches {
                            return owner.applyAuthorizationEvidenceSnapshots(authSnapshots)
                        } else {
                            // 本实例重置或跨实例重置后：统一阻止旧代次宽限/过期写回，但仍持久化已验证交易本身的撤销墓碑（R11 P0-4 / R10 P1-7）。
                            let revocationsOnly = authSnapshots.filter { $0.revocationDate != nil || $0.renewalState == .revoked }
                            guard !revocationsOnly.isEmpty else { return 0 }
                            return owner.applyAuthorizationEvidenceSnapshots(revocationsOnly)
                        }
                    }
                    selfRevisionBumps += delta
                }
            } catch {
                lastError = error
            }
        }
        if !anySucceeded, let lastError {
            throw lastError
        }
        return (GroupStatusFetchResult(snapshots: allSnapshots, winBackOfferIDs: allWinBackIDs), selfRevisionBumps)
    }

    private nonisolated static func mapRenewalStateStatic(_ state: Product.SubscriptionInfo.RenewalState) -> RenewalState {
        switch state {
        case .subscribed: return .subscribed
        case .inGracePeriod: return .inGracePeriod
        case .inBillingRetryPeriod: return .inBillingRetryPeriod
        case .expired: return .expired
        case .revoked: return .revoked
        default: return .expired
        }
    }

    private nonisolated static func extractGroupStatusResult(
        from statuses: [Product.SubscriptionInfo.Status],
        allowedProductIDs: Set<String>
    ) -> GroupStatusFetchResult {
        var winBackIDs: [String] = []
        var snapshots: [VerifiedSubscriptionStatusSnapshot] = []
        for status in statuses {
            guard case .verified(let tx) = status.transaction,
                  allowedProductIDs.contains(tx.productID) else { continue }
            let mappedState = mapRenewalStateStatic(status.state)
            if case .verified(let renewalInfo) = status.renewalInfo {
                if #available(iOS 18.0, macOS 15.0, tvOS 18.0, watchOS 11.0, *) {
                    for id in renewalInfo.eligibleWinBackOfferIDs where !winBackIDs.contains(id) {
                        winBackIDs.append(id)
                    }
                }
                snapshots.append(VerifiedSubscriptionStatusSnapshot(
                    productID: tx.productID,
                    id: tx.id,
                    originalID: tx.originalID,
                    ownershipType: tx.ownershipType,
                    purchaseDate: tx.purchaseDate,
                    expirationDate: tx.expirationDate,
                    signedDate: tx.signedDate,
                    revocationDate: tx.revocationDate,
                    renewalState: mappedState,
                    renewalInfoVerified: true,
                    renewalInfoSignedDate: renewalInfo.signedDate,
                    willAutoRenew: renewalInfo.willAutoRenew,
                    gracePeriodExpirationDate: renewalInfo.gracePeriodExpirationDate
                ))
            } else if tx.revocationDate != nil || mappedState == .revoked {
                // 续订信息未通过验证时：仅保留已验证交易本身的撤销事实，不采信未验证的续订意图或宽限期（R5 P0-4）。
                snapshots.append(VerifiedSubscriptionStatusSnapshot(
                    productID: tx.productID,
                    id: tx.id,
                    originalID: tx.originalID,
                    ownershipType: tx.ownershipType,
                    purchaseDate: tx.purchaseDate,
                    expirationDate: tx.expirationDate,
                    signedDate: tx.signedDate,
                    revocationDate: tx.revocationDate,
                    renewalState: .revoked,
                    renewalInfoVerified: false,
                    renewalInfoSignedDate: nil,
                    willAutoRenew: nil,
                    gracePeriodExpirationDate: nil
                ))
            }
        }
        return GroupStatusFetchResult(snapshots: snapshots, winBackOfferIDs: winBackIDs)
    }

    /// 抽取所有影响授权边界的已验证状态证据（撤销、已验证过期、已验证账单宽限截止时间），
    /// 供逐组即时消费与异步门禁降级路径统一收敛，避免发布序竞争或本查询自身 revision 推进丢弃有效失效证据（R9 P0-1 / P0-2）。
    private nonisolated static func extractAuthorizationEvidenceSnapshots(
        from snapshots: [VerifiedSubscriptionStatusSnapshot]
    ) -> [VerifiedSubscriptionStatusSnapshot] {
        snapshots.compactMap { snap in
            if snap.revocationDate != nil || snap.renewalState == .revoked {
                return VerifiedSubscriptionStatusSnapshot(
                    productID: snap.productID,
                    id: snap.id,
                    originalID: snap.originalID,
                    ownershipType: snap.ownershipType,
                    purchaseDate: snap.purchaseDate,
                    expirationDate: snap.expirationDate,
                    signedDate: snap.signedDate,
                    revocationDate: snap.revocationDate,
                    renewalState: .revoked,
                    renewalInfoVerified: false,
                    renewalInfoSignedDate: nil,
                    willAutoRenew: nil,
                    gracePeriodExpirationDate: nil
                )
            }
            if snap.renewalInfoVerified && (snap.renewalState == .expired || snap.renewalState == .inBillingRetryPeriod) {
                return snap
            }
            if snap.renewalInfoVerified && snap.renewalState == .inGracePeriod {
                return snap
            }
            return nil
        }
    }

    private nonisolated static func extractRevocationSnapshots(
        from snapshots: [VerifiedSubscriptionStatusSnapshot]
    ) -> [VerifiedSubscriptionStatusSnapshot] {
        snapshots.compactMap { snap in
            guard snap.revocationDate != nil || snap.renewalState == .revoked else { return nil }
            return VerifiedSubscriptionStatusSnapshot(
                productID: snap.productID,
                id: snap.id,
                originalID: snap.originalID,
                ownershipType: snap.ownershipType,
                purchaseDate: snap.purchaseDate,
                expirationDate: snap.expirationDate,
                signedDate: snap.signedDate,
                revocationDate: snap.revocationDate,
                renewalState: .revoked,
                renewalInfoVerified: false,
                renewalInfoSignedDate: nil,
                willAutoRenew: nil,
                gracePeriodExpirationDate: nil
            )
        }
    }

    /// 跨 `await` 查询订阅组状态与报价资格时绝不强持有 `StoreKitManager`，仅在提交结果时短暂进入 MainActor（R4 P2-1 / R8 P0-5）。
    private nonisolated static func refreshMetadataWithoutRetainingOwner(
        ownerRef: WeakManagerRef,
        expectedResetEpoch: Int,
        expectedGeneration: Int?,
        expectedRevision: Int?,
        recalculateStatus: Bool,
        optimizeOffer: Bool,
        loadPromotionalOffers: Bool = false,
        skipStatusWhenProductsEmpty: Bool = false
    ) async {
        let initial: (
            subsToQuery: [Product.SubscriptionInfo],
            allowedSubIDs: Set<String>,
            generation: Int,
            revision: Int,
            requestID: UInt64,
            resetRegistryGeneration: UInt64,
            productsEmpty: Bool,
            testGroups: [String]?,
            testFetcher: (@Sendable (String) async throws -> GroupStatusFetchResult)?
        )? = await MainActor.run {
            guard let owner = ownerRef.value,
                  !Task.isCancelled,
                  owner.resetEpoch == expectedResetEpoch else { return nil }
            if let expectedGeneration, owner.productsLoadGeneration != expectedGeneration { return nil }
            if let expectedRevision, owner.entitlementRevision != expectedRevision { return nil }
            owner.groupStatusRequestCounter &+= 1
            return (
                owner.collectUniqueAutoRenewableSubscriptions(),
                owner.subscriptionProductIDSet,
                expectedGeneration ?? owner.productsLoadGeneration,
                expectedRevision ?? owner.entitlementRevision,
                owner.groupStatusRequestCounter,
                NamespaceResetRegistry.shared.generation(for: owner.config.namespace),
                owner.products.isEmpty && owner.testGroupStatusFetcherOverride == nil,
                owner.testGroupStatusGroupsOverride,
                owner.testGroupStatusFetcherOverride
            )
        }
        guard let initial, !Task.isCancelled else { return }

        if !(skipStatusWhenProductsEmpty && initial.productsEmpty) {
            let statusResult: Result<(result: GroupStatusFetchResult, selfRevisionBumps: Int), Error>?
            if initial.subsToQuery.isEmpty && initial.testFetcher == nil {
                statusResult = nil
            } else {
                do {
                    let fetched = try await Self.fetchAllGroupStatusResults(
                        ownerRef: ownerRef,
                        expectedResetEpoch: expectedResetEpoch,
                        expectedResetRegistryGeneration: initial.resetRegistryGeneration,
                        subscriptions: initial.subsToQuery,
                        allowedProductIDs: initial.allowedSubIDs,
                        testGroupsOverride: initial.testGroups,
                        testFetcherOverride: initial.testFetcher
                    )
                    statusResult = .success(fetched)
                } catch {
                    statusResult = .failure(error)
                }
            }
            let wasCancelled = Task.isCancelled
            let canContinue: Bool = await MainActor.run {
                guard let owner = ownerRef.value else { return false }
                let localResetMatches = owner.resetEpoch == expectedResetEpoch
                let resetRegistryMatches = NamespaceResetRegistry.shared.generation(for: owner.config.namespace) == initial.resetRegistryGeneration
                let generationMatches = owner.productsLoadGeneration == initial.generation
                var expectedPostRevision = initial.revision
                if let statusResult {
                    switch statusResult {
                    case .success(let fetched):
                        expectedPostRevision = initial.revision + fetched.selfRevisionBumps
                        owner.consumeAsyncGroupStatusSnapshots(
                            fetched.result.snapshots,
                            winBackOfferIDs: fetched.result.winBackOfferIDs,
                            expectedResetEpoch: expectedResetEpoch,
                            expectedResetRegistryGeneration: initial.resetRegistryGeneration,
                            expectedGeneration: initial.generation,
                            expectedCommittedRevision: expectedPostRevision,
                            requestID: initial.requestID,
                            allowFullPublish: !wasCancelled && !Task.isCancelled
                        )
                    case .failure(let error):
                        if !wasCancelled && !Task.isCancelled
                            && localResetMatches
                            && resetRegistryMatches
                            && generationMatches
                            && owner.entitlementRevision == initial.revision
                            && initial.requestID >= owner.lastPublishedGroupStatusRequestID {
                            owner.eligibleWinBackOfferIDs = []
                            owner.renewalInfoVerified = false
                            owner.entitlementWillAutoRenew = true
                            owner.renewalMetadataSourceKey = nil
                            owner.renewalMetadataTransactionID = nil
                            owner.renewalMetadataSignedDate = nil
                            storeLog.error("Failed to update subscription group status: \(String(describing: error), privacy: .public)")
                        }
                    }
                } else if !wasCancelled && !Task.isCancelled
                    && localResetMatches
                    && resetRegistryMatches
                    && generationMatches
                    && owner.entitlementRevision == initial.revision
                    && initial.requestID >= owner.lastPublishedGroupStatusRequestID
                    && !initial.productsEmpty {
                    owner.eligibleWinBackOfferIDs = []
                }
                guard !wasCancelled && !Task.isCancelled && localResetMatches && resetRegistryMatches && generationMatches else { return false }
                if recalculateStatus && owner.entitlementRevision == expectedPostRevision {
                    if !skipStatusWhenProductsEmpty || owner.hasAuthoritativeOrActiveState() {
                        owner.calculateUserStatusFromPurchases()
                    }
                }
                if let expectedRevision, owner.entitlementRevision != expectedRevision && owner.entitlementRevision != expectedPostRevision {
                    return false
                }
                return !Task.isCancelled
            }
            guard canContinue, !Task.isCancelled else { return }
        }

        let snapshotProducts: [Product]? = await MainActor.run {
            guard let owner = ownerRef.value,
                  !Task.isCancelled,
                  owner.resetEpoch == expectedResetEpoch,
                  NamespaceResetRegistry.shared.generation(for: owner.config.namespace) == initial.resetRegistryGeneration,
                  owner.productsLoadGeneration == initial.generation else { return nil }
            return owner.products
        }
        guard let snapshotProducts, !Task.isCancelled else { return }

        let eligibleIntro = await Self.computeEligibleIntroProductIDs(from: snapshotProducts)
        guard !Task.isCancelled else { return }

        await MainActor.run {
            guard let owner = ownerRef.value,
                  !Task.isCancelled,
                  owner.resetEpoch == expectedResetEpoch,
                  NamespaceResetRegistry.shared.generation(for: owner.config.namespace) == initial.resetRegistryGeneration,
                  owner.productsLoadGeneration == initial.generation else { return }
            owner.eligibleIntroductoryOfferProductIDs = eligibleIntro
            if loadPromotionalOffers {
                owner.loadPromotionalOffers()
            }
            if optimizeOffer {
                owner.recomputeCurrentOfferSynchronously()
            }
        }
    }

    private nonisolated static func optimizeOfferWithoutRetainingOwner(
        ownerRef: WeakManagerRef,
        expectedResetEpoch: Int
    ) async {
        let snapshot: (products: [Product], generation: Int, resetRegistryGeneration: UInt64)? = await MainActor.run {
            guard let owner = ownerRef.value,
                  !Task.isCancelled,
                  owner.resetEpoch == expectedResetEpoch else { return nil }
            return (owner.products, owner.productsLoadGeneration, NamespaceResetRegistry.shared.generation(for: owner.config.namespace))
        }
        guard let snapshot, !Task.isCancelled else { return }
        let eligibleIntro = await Self.computeEligibleIntroProductIDs(from: snapshot.products)
        guard !Task.isCancelled else { return }
        await MainActor.run {
            guard let owner = ownerRef.value,
                  !Task.isCancelled,
                  owner.resetEpoch == expectedResetEpoch,
                  NamespaceResetRegistry.shared.generation(for: owner.config.namespace) == snapshot.resetRegistryGeneration,
                  owner.productsLoadGeneration == snapshot.generation else { return }
            owner.eligibleIntroductoryOfferProductIDs = eligibleIntro
            owner.recomputeCurrentOfferSynchronously()
        }
    }

    private func checkVerified<T>(_ result: VerificationResult<T>) throws -> T {
        switch result {
        case .unverified: throw StoreError.failedVerification
        case .verified(let safe): return safe
        }
    }

    // MARK: - User Status & Subscription Group Status

    private func updateUserStatus(refreshPurchases: Bool = true) async {
        let entryResetEpoch = resetEpoch
        if refreshPurchases {
            do { try await updateUserPurchases() } catch { return }
        }
        guard !Task.isCancelled, resetEpoch == entryResetEpoch else { return }
        let revision = entitlementRevision
        let generation = productsLoadGeneration
        await updateSubscriptionGroupStatus(expectedGeneration: generation, expectedResetEpoch: entryResetEpoch)
        guard !Task.isCancelled, resetEpoch == entryResetEpoch else { return }
        if revision == entitlementRevision {
            calculateUserStatusFromPurchases()
        }
        await updateOfferEligibility(expectedGeneration: generation, expectedResetEpoch: entryResetEpoch)
    }

    private func calculateUserStatusFromPurchases() {
        pruneExpiredNonGraceRecords(now: Date())
        let facts = EntitlementFacts(
            hasActiveSubscription: entitlementHasActiveSubscription,
            hasLifetime: hasDurableLifetime(),
            isTrial: entitlementIsTrial,
            willAutoRenew: resolvedWillAutoRenew(hasActiveSubscription: entitlementHasActiveSubscription),
            hadSubscriptionHistory: hadSubscriptionHistory(),
            renewalState: subscriptionGroupStatus,
            hasOfflineEvidence: hasOfflineEvidence()
        )
        userStatus = EntitlementStateResolver.userStatus(from: facts)
        saveCachedUserStatus()
    }

    private func collectUniqueAutoRenewableSubscriptions() -> [Product.SubscriptionInfo] {
        var seenGroups: Set<String> = []
        var subscriptionsToQuery: [Product.SubscriptionInfo] = []
        for product in products where product.type == .autoRenewable {
            guard let sub = product.subscription else { continue }
            if seenGroups.insert(sub.subscriptionGroupID).inserted {
                subscriptionsToQuery.append(sub)
            }
        }
        return subscriptionsToQuery
    }

    private nonisolated static func fetchAllVerifiedSubscriptionStatuses(
        subscriptions: [Product.SubscriptionInfo],
        allowedProductIDs: Set<String>
    ) async throws -> [Product.SubscriptionInfo.Status] {
        guard !subscriptions.isEmpty else { return [] }
        var verified: [Product.SubscriptionInfo.Status] = []
        var anySucceeded = false
        var lastError: Error?

        for sub in subscriptions {
            do {
                let statuses = try await sub.status
                anySucceeded = true
                for status in statuses {
                    // 只要交易本身通过验证且属于目录商品即纳入，不因 renewalInfo 未验证而整体丢弃已验证退款（R5 P0-4）。
                    guard case .verified(let tx) = status.transaction,
                          allowedProductIDs.contains(tx.productID) else { continue }
                    verified.append(status)
                }
            } catch {
                lastError = error
            }
        }
        if !anySucceeded, let lastError {
            throw lastError
        }
        return verified
    }

    private func fetchAllVerifiedSubscriptionStatuses() async throws -> [Product.SubscriptionInfo.Status] {
        try await Self.fetchAllVerifiedSubscriptionStatuses(
            subscriptions: collectUniqueAutoRenewableSubscriptions(),
            allowedProductIDs: subscriptionProductIDSet
        )
    }

    private func selectPrioritizedStatus(
        from verifiedStatuses: [Product.SubscriptionInfo.Status]
    ) -> Product.SubscriptionInfo.Status? {
        let activeID = activeTransaction?.id
        return verifiedStatuses.max { lhs, rhs in
            let lPrio = renewalStatePriority(mapRenewalState(lhs.state))
            let rPrio = renewalStatePriority(mapRenewalState(rhs.state))
            if lPrio != rPrio { return lPrio < rPrio }
            let lTx: Transaction? = { if case .verified(let t) = lhs.transaction { return t }; return nil }()
            let rTx: Transaction? = { if case .verified(let t) = rhs.transaction { return t }; return nil }()
            if let activeID {
                let lMatches = lTx?.id == activeID
                let rMatches = rTx?.id == activeID
                if lMatches != rMatches { return !lMatches && rMatches }
            }
            let lExp = lTx?.expirationDate ?? .distantPast
            let rExp = rTx?.expirationDate ?? .distantPast
            if lExp != rExp { return lExp < rExp }
            let lPurch = lTx?.purchaseDate ?? .distantPast
            let rPurch = rTx?.purchaseDate ?? .distantPast
            return lPurch < rPurch
        }
    }

    internal func updateSubscriptionGroupStatus(
        expectedGeneration: Int? = nil,
        expectedResetEpoch: Int? = nil
    ) async {
        let subscriptions = collectUniqueAutoRenewableSubscriptions()
        let testFetcher = testGroupStatusFetcherOverride
        let testGroups = testGroupStatusGroupsOverride
        guard !subscriptions.isEmpty || testFetcher != nil else {
            eligibleWinBackOfferIDs = []
            return
        }
        let revision = entitlementRevision
        let generationAtEntry = expectedGeneration ?? productsLoadGeneration
        let resetAtEntry = expectedResetEpoch ?? resetEpoch
        let resetRegistryAtEntry = NamespaceResetRegistry.shared.generation(for: config.namespace)
        groupStatusRequestCounter &+= 1
        let requestID = groupStatusRequestCounter
        let ownerRef = WeakManagerRef(self)
        do {
            let fetched = try await Self.fetchAllGroupStatusResults(
                ownerRef: ownerRef,
                expectedResetEpoch: resetAtEntry,
                expectedResetRegistryGeneration: resetRegistryAtEntry,
                subscriptions: subscriptions,
                allowedProductIDs: subscriptionProductIDSet,
                testGroupsOverride: testGroups,
                testFetcherOverride: testFetcher
            )
            // 区分本查询逐组消费产生的自增 revision 与外部并发修订，并核验共享重置代数与单调请求序号（R10 P1-7 / R9 P0-1 / P0-2）。
            consumeAsyncGroupStatusSnapshots(
                fetched.result.snapshots,
                winBackOfferIDs: fetched.result.winBackOfferIDs,
                expectedResetEpoch: resetAtEntry,
                expectedResetRegistryGeneration: resetRegistryAtEntry,
                expectedGeneration: generationAtEntry,
                expectedCommittedRevision: revision + fetched.selfRevisionBumps,
                requestID: requestID,
                allowFullPublish: !Task.isCancelled
            )
        } catch {
            // 失败分支核验共享重置代数、generation、revision 与单调请求序号（R10 P1-7 / R9 P0-2 / R8 P1-6）。
            guard !Task.isCancelled,
                  resetEpoch == resetAtEntry,
                  NamespaceResetRegistry.shared.generation(for: config.namespace) == resetRegistryAtEntry,
                  productsLoadGeneration == generationAtEntry,
                  entitlementRevision == revision,
                  requestID >= lastPublishedGroupStatusRequestID else { return }
            self.eligibleWinBackOfferIDs = []
            self.renewalInfoVerified = false
            self.entitlementWillAutoRenew = true
            self.renewalMetadataSourceKey = nil
            self.renewalMetadataTransactionID = nil
            storeLog.error("Failed to update subscription group status: \(String(describing: error), privacy: .public)")
        }
    }

    struct VerifiedSubscriptionStatusSnapshot: Sendable {
        let productID: String
        let id: UInt64
        let originalID: UInt64
        let ownershipType: Transaction.OwnershipType?
        let purchaseDate: Date
        let expirationDate: Date?
        let signedDate: Date
        let revocationDate: Date?
        let renewalState: RenewalState
        let renewalInfoVerified: Bool
        let renewalInfoSignedDate: Date?
        let willAutoRenew: Bool?
        let gracePeriodExpirationDate: Date?

        init(
            productID: String,
            id: UInt64,
            originalID: UInt64,
            ownershipType: Transaction.OwnershipType?,
            purchaseDate: Date,
            expirationDate: Date?,
            signedDate: Date,
            revocationDate: Date?,
            renewalState: RenewalState,
            renewalInfoVerified: Bool = true,
            renewalInfoSignedDate: Date? = nil,
            willAutoRenew: Bool?,
            gracePeriodExpirationDate: Date?
        ) {
            self.productID = productID
            self.id = id
            self.originalID = originalID
            self.ownershipType = ownershipType
            self.purchaseDate = purchaseDate
            self.expirationDate = expirationDate
            self.signedDate = signedDate
            self.revocationDate = revocationDate
            self.renewalState = renewalState
            self.renewalInfoVerified = renewalInfoVerified
            self.renewalInfoSignedDate = renewalInfoSignedDate
            self.willAutoRenew = willAutoRenew
            self.gracePeriodExpirationDate = gracePeriodExpirationDate
        }
    }

    private func applyVerifiedSubscriptionStatuses(_ verifiedStatuses: [Product.SubscriptionInfo.Status]) {
        if #available(iOS 18.0, macOS 15.0, tvOS 18.0, watchOS 11.0, *) {
            var winBackIDs: [String] = []
            for status in verifiedStatuses {
                guard case .verified(let info) = status.renewalInfo else { continue }
                for id in info.eligibleWinBackOfferIDs where !winBackIDs.contains(id) { winBackIDs.append(id) }
            }
            self.eligibleWinBackOfferIDs = winBackIDs
        }

        let snapshots: [VerifiedSubscriptionStatusSnapshot] = verifiedStatuses.compactMap { status in
            guard case .verified(let tx) = status.transaction else { return nil }
            let mappedState = mapRenewalState(status.state)
            if case .verified(let renewalInfo) = status.renewalInfo {
                return VerifiedSubscriptionStatusSnapshot(
                    productID: tx.productID,
                    id: tx.id,
                    originalID: tx.originalID,
                    ownershipType: tx.ownershipType,
                    purchaseDate: tx.purchaseDate,
                    expirationDate: tx.expirationDate,
                    signedDate: tx.signedDate,
                    revocationDate: tx.revocationDate,
                    renewalState: mappedState,
                    renewalInfoVerified: true,
                    renewalInfoSignedDate: renewalInfo.signedDate,
                    willAutoRenew: renewalInfo.willAutoRenew,
                    gracePeriodExpirationDate: renewalInfo.gracePeriodExpirationDate
                )
            } else {
                // 续订信息未通过验证时：仅保留已验证交易本身的撤销事实，不采信未验证的续订意图或宽限期（R5 P0-4）。
                guard tx.revocationDate != nil || mappedState == .revoked else { return nil }
                return VerifiedSubscriptionStatusSnapshot(
                    productID: tx.productID,
                    id: tx.id,
                    originalID: tx.originalID,
                    ownershipType: tx.ownershipType,
                    purchaseDate: tx.purchaseDate,
                    expirationDate: tx.expirationDate,
                    signedDate: tx.signedDate,
                    revocationDate: tx.revocationDate,
                    renewalState: .revoked,
                    renewalInfoVerified: false,
                    renewalInfoSignedDate: nil,
                    willAutoRenew: nil,
                    gracePeriodExpirationDate: nil
                )
            }
        }

        applyVerifiedSubscriptionStatusSnapshots(snapshots)
    }

    /// 供异步组状态查询（生产 `refreshMetadataWithoutRetainingOwner` / `updateSubscriptionGroupStatus` 与测试共用）
    /// 在 resetEpoch 通过后统一执行代次/修订号/单调请求序号门禁：
    /// 即使任务取消、并发商品加载推进代次、较早空查询先完成或外部修订漂移，所有已验证授权证据（退款、过期、宽限截止时间）均按版本独立收敛（R9 P0-1 / P0-2）。
    func consumeAsyncGroupStatusSnapshots(
        _ snapshots: [VerifiedSubscriptionStatusSnapshot],
        winBackOfferIDs: [String]? = nil,
        expectedResetEpoch: Int,
        expectedResetRegistryGeneration: UInt64? = nil,
        expectedGeneration: Int,
        expectedCommittedRevision: Int,
        requestID: UInt64? = nil,
        allowFullPublish: Bool = true
    ) {
        let localResetMatches = (resetEpoch == expectedResetEpoch)
        let resetRegistryMatches = expectedResetRegistryGeneration.map {
            NamespaceResetRegistry.shared.generation(for: config.namespace) == $0
        } ?? true
        if !localResetMatches || !resetRegistryMatches {
            // 本实例重置或跨实例重置前启动的组状态查询均绝不得发布旧代次 Win-Back/续订意图或写回旧宽限，
            // 但统一持久化已验证交易本身的撤销事实（R11 P0-4 / R10 P1-7）。
            let revocationsOnly = snapshots.filter { $0.revocationDate != nil || $0.renewalState == .revoked }
            guard !revocationsOnly.isEmpty else { return }
            _ = applyAuthorizationEvidenceSnapshots(revocationsOnly)
            return
        }
        let orderAllowsFullPublish = requestID.map { $0 >= lastPublishedGroupStatusRequestID } ?? true
        if allowFullPublish
            && productsLoadGeneration == expectedGeneration
            && entitlementRevision == expectedCommittedRevision
            && orderAllowsFullPublish {
            if let winBackOfferIDs {
                self.eligibleWinBackOfferIDs = winBackOfferIDs
            }
            applyVerifiedSubscriptionStatusSnapshots(snapshots)
            if let requestID, requestID > lastPublishedGroupStatusRequestID {
                lastPublishedGroupStatusRequestID = requestID
            }
        } else {
            // 降级路径仍独立收敛全部已验证授权证据（退款、已验证过期与宽限截止时间），绝不因空结果抢占发布权或取消而丢失（R9 P0-1 / P0-2）。
            let authOnly = Self.extractAuthorizationEvidenceSnapshots(from: snapshots)
            guard !authOnly.isEmpty else { return }
            _ = applyAuthorizationEvidenceSnapshots(authOnly)
        }
    }

    @discardableResult
    private func applyAuthorizationEvidenceSnapshots(_ authSnapshots: [VerifiedSubscriptionStatusSnapshot]) -> Int {
        guard !authSnapshots.isEmpty else { return 0 }
        let beforeRev = entitlementRevision
        let hasRevocation = authSnapshots.contains { $0.revocationDate != nil || $0.renewalState == .revoked }
        _ = reconcileRecords(withStatusSnapshots: authSnapshots)
        reconcileDerivedGroupStatusAfterMutation(
            revokedAnySubscription: hasRevocation,
            removedAnySubscription: true
        )
        calculateUserStatusFromPurchases()
        return entitlementRevision - beforeRev
    }

    /// 供测试与内部查询获取当前异步门禁快照（resetEpoch / generation / committedRevision）。
    func captureAsyncGroupStatusGateForTesting() -> (resetEpoch: Int, generation: Int, committedRevision: Int) {
        (resetEpoch, productsLoadGeneration, entitlementRevision)
    }

    /// 仅从已验证组状态中抽取并收敛授权影响证据（R6/R7/R9 P0-1）。
    private func applyVerifiedRevocationsOnly(from verifiedStatuses: [Product.SubscriptionInfo.Status]) {
        let extracted = Self.extractGroupStatusResult(from: verifiedStatuses, allowedProductIDs: subscriptionProductIDSet)
        _ = applyAuthorizationEvidenceSnapshots(Self.extractAuthorizationEvidenceSnapshots(from: extracted.snapshots))
    }

    /// 供生产状态刷新与单元测试共用的逐来源订阅组状态收敛入口（R5 P0-4 / P1-2 / P1-5 / 新 P1-1 / 新 P2）。
    func applyVerifiedSubscriptionStatusSnapshots(_ snapshots: [VerifiedSubscriptionStatusSnapshot]) {
        guard !snapshots.isEmpty else {
            self.renewalInfoVerified = false
            self.entitlementWillAutoRenew = true
            self.renewalMetadataSourceKey = nil
            self.renewalMetadataTransactionID = nil
            if !self.entitlementHasActiveSubscription && self.subscriptionGroupStatus != .revoked {
                self.subscriptionGroupStatus = .expired
            }
            return
        }

        // 先逐来源挑选通过版本与墓碑核验的胜出状态并收敛本地记录，再推导全局组状态（R5 P1-2）。
        let effectiveWinningSnapshots = reconcileRecords(withStatusSnapshots: snapshots)
        let now = Date()
        let activeSubRecords = activeEntitlementRecords.values.filter {
            $0.productType == .autoRenewable && !isRecordExpired($0, now: now)
        }
        let bestActiveSub = activeSubRecords.max { Self.recordPrecedes($0, $1) }
        let prioritized = selectPrioritizedSnapshot(from: effectiveWinningSnapshots, primaryActive: bestActiveSub)
        let state = prioritized?.renewalState ?? .expired
        if let chosen = prioritized {
            if entitlementHasActiveSubscription {
                let chosenSourceKey = EntitlementSourceKey(
                    productID: chosen.productID,
                    originalID: chosen.originalID,
                    ownershipType: chosen.ownershipType
                )
                // 发布续订意图前必须确认选中状态与当前主要活跃订阅来源及交易 ID 匹配，
                // 防止来源替换后迟到的非匹配组状态重新污染续订意图（R10 P1-4 / ARCH.md）。
                let chosenMatchesPrimaryActive: Bool = {
                    guard let primary = bestActiveSub else { return false }
                    guard primary.productID == chosen.productID else { return false }
                    if let primaryID = primary.id, primaryID != chosen.id { return false }
                    guard primary.key.ownershipKind == chosenSourceKey.ownershipKind else { return false }
                    if let pChain = primary.key.chainID, let cChain = chosenSourceKey.chainID, pChain != cChain {
                        return false
                    }
                    return true
                }()
                if chosenMatchesPrimaryActive,
                   (state == .subscribed || state == .inGracePeriod),
                   chosen.renewalInfoVerified,
                   let willRenew = chosen.willAutoRenew {
                    self.subscriptionGroupStatus = state
                    self.entitlementWillAutoRenew = willRenew
                    self.renewalInfoVerified = true
                    self.renewalMetadataSourceKey = chosenSourceKey
                    self.renewalMetadataTransactionID = chosen.id
                    if let incomingSig = chosen.renewalInfoSignedDate {
                        if let existingSig = self.renewalMetadataSignedDate,
                           existingSig.timeIntervalSince1970 > incomingSig.timeIntervalSince1970 + Self.dateOrderingEpsilon {
                            // keep newer verified renewal signature
                        } else {
                            self.renewalMetadataSignedDate = incomingSig
                        }
                    }
                } else {
                    self.subscriptionGroupStatus = (bestActiveSub?.provenByCurrentEntitlements == true) ? .inGracePeriod : .subscribed
                    self.renewalInfoVerified = false
                    self.entitlementWillAutoRenew = true
                    self.renewalMetadataSourceKey = nil
                    self.renewalMetadataTransactionID = nil
                    self.renewalMetadataSignedDate = nil
                }
            } else if state == .revoked && offlineCachedSubscriptionIDs.isEmpty {
                self.subscriptionGroupStatus = .revoked
                self.renewalInfoVerified = false
                self.entitlementWillAutoRenew = true
                self.renewalMetadataSourceKey = nil
                self.renewalMetadataTransactionID = nil
                self.renewalMetadataSignedDate = nil
            } else {
                self.subscriptionGroupStatus = .expired
                self.renewalInfoVerified = false
                self.entitlementWillAutoRenew = true
                self.renewalMetadataSourceKey = nil
                self.renewalMetadataTransactionID = nil
                self.renewalMetadataSignedDate = nil
            }
        } else if !effectiveWinningSnapshots.isEmpty {
            self.subscriptionGroupStatus = entitlementHasActiveSubscription ? .subscribed : state
            self.renewalInfoVerified = false
            self.entitlementWillAutoRenew = true
            self.renewalMetadataSourceKey = nil
            self.renewalMetadataTransactionID = nil
            self.renewalMetadataSignedDate = nil
        }
        calculateUserStatusFromPurchases()
    }

    private func selectPrioritizedSnapshot(
        from snapshots: [VerifiedSubscriptionStatusSnapshot],
        primaryActive: EntitlementRecord? = nil
    ) -> VerifiedSubscriptionStatusSnapshot? {
        let activeID = primaryActive?.id ?? activeTransaction?.id
        let activeProductID = primaryActive?.productID
        return snapshots.max { lhs, rhs in
            if let activeID {
                let lMatches = lhs.id == activeID && (activeProductID == nil || lhs.productID == activeProductID)
                let rMatches = rhs.id == activeID && (activeProductID == nil || rhs.productID == activeProductID)
                if lMatches != rMatches { return !lMatches && rMatches }
            }
            let lPrio = renewalStatePriority(lhs.renewalState)
            let rPrio = renewalStatePriority(rhs.renewalState)
            if lPrio != rPrio { return lPrio < rPrio }
            let lExp = lhs.expirationDate ?? .distantPast
            let rExp = rhs.expirationDate ?? .distantPast
            if lExp != rExp { return lExp < rExp }
            if lhs.purchaseDate != rhs.purchaseDate { return lhs.purchaseDate < rhs.purchaseDate }
            return lhs.id < rhs.id
        }
    }

    /// 语义决胜顺序：已验证续订信息 > 未验证；更新的 `renewalInfo.signedDate` 优先；
    /// 同版本下不自动续订 > 自动续订（保守）；更早（保守）的宽限截止时间 > 更晚或缺失（R6/R7 P1-6 / 新 P2）。
    private func renewalSemanticPrecedes(
        _ lhs: VerifiedSubscriptionStatusSnapshot,
        _ rhs: VerifiedSubscriptionStatusSnapshot
    ) -> Bool {
        let lVer = lhs.renewalInfoVerified ? 1 : 0
        let rVer = rhs.renewalInfoVerified ? 1 : 0
        if lVer != rVer { return lVer < rVer }
        let lSig = lhs.renewalInfoSignedDate ?? .distantPast
        let rSig = rhs.renewalInfoSignedDate ?? .distantPast
        if lSig != rSig { return lSig < rSig }
        let lAuto = (lhs.willAutoRenew == false) ? 1 : ((lhs.willAutoRenew == true) ? 0 : -1)
        let rAuto = (rhs.willAutoRenew == false) ? 1 : ((rhs.willAutoRenew == true) ? 0 : -1)
        if lAuto != rAuto { return lAuto < rAuto }
        // 明确截止时间优于缺失；均有截止时间时更早（更保守）的截止时间胜出。
        let lHasGrace = lhs.gracePeriodExpirationDate != nil ? 1 : 0
        let rHasGrace = rhs.gracePeriodExpirationDate != nil ? 1 : 0
        if lHasGrace != rHasGrace { return lHasGrace < rHasGrace }
        if let lEnd = lhs.gracePeriodExpirationDate, let rEnd = rhs.gracePeriodExpirationDate, lEnd != rEnd {
            return lEnd > rEnd
        }
        return false
    }

    /// 同一交易 ID 内的严格语义全序（满足传递性与严格弱序）：
    /// 同 `(purchaseDate, expirationDate)` 下按有效证据时间（撤销取 `signedDate`，非撤销取已验证 `renewalInfoSignedDate ?? signedDate`）
    /// 先行裁决，确保同批次内更新的已验证 `.expired`（R3 > R2）不被 `.inGracePeriod` 静态优先级覆盖（R11 P0-1A）。
    private func sameIDSnapshotPrecedes(
        _ lhs: VerifiedSubscriptionStatusSnapshot,
        _ rhs: VerifiedSubscriptionStatusSnapshot
    ) -> Bool {
        if lhs.purchaseDate != rhs.purchaseDate { return lhs.purchaseDate < rhs.purchaseDate }
        let lExp = lhs.expirationDate ?? .distantPast
        let rExp = rhs.expirationDate ?? .distantPast
        if lExp != rExp { return lExp < rExp }
        let lRev = (lhs.renewalState == .revoked || lhs.revocationDate != nil) ? 1 : 0
        let rRev = (rhs.renewalState == .revoked || rhs.revocationDate != nil) ? 1 : 0
        let lEffectiveTime: Date = (lRev == 1)
            ? lhs.signedDate
            : (lhs.renewalInfoVerified ? (lhs.renewalInfoSignedDate ?? lhs.signedDate) : lhs.signedDate)
        let rEffectiveTime: Date = (rRev == 1)
            ? rhs.signedDate
            : (rhs.renewalInfoVerified ? (rhs.renewalInfoSignedDate ?? rhs.signedDate) : rhs.signedDate)
        if lEffectiveTime != rEffectiveTime { return lEffectiveTime < rEffectiveTime }
        if lRev != rRev { return lRev < rRev }
        let lVer = lhs.renewalInfoVerified ? 1 : 0
        let rVer = rhs.renewalInfoVerified ? 1 : 0
        if lVer != rVer { return lVer < rVer }
        if lhs.signedDate != rhs.signedDate { return lhs.signedDate < rhs.signedDate }
        let lPrio = renewalStatePriority(lhs.renewalState)
        let rPrio = renewalStatePriority(rhs.renewalState)
        if lPrio != rPrio { return lPrio < rPrio }
        return renewalSemanticPrecedes(lhs, rhs)
    }

    /// 跨交易 ID 的来源候选统一严格全序（满足严格弱序，不存在比较环，R6 新 P2）。
    private func crossIDSnapshotPrecedes(
        _ lhs: VerifiedSubscriptionStatusSnapshot,
        _ rhs: VerifiedSubscriptionStatusSnapshot
    ) -> Bool {
        if lhs.purchaseDate != rhs.purchaseDate { return lhs.purchaseDate < rhs.purchaseDate }
        let lExp = lhs.expirationDate ?? .distantPast
        let rExp = rhs.expirationDate ?? .distantPast
        if lExp != rExp { return lExp < rExp }
        if lhs.signedDate != rhs.signedDate { return lhs.signedDate < rhs.signedDate }
        let lPrio = renewalStatePriority(lhs.renewalState)
        let rPrio = renewalStatePriority(rhs.renewalState)
        if lPrio != rPrio { return lPrio < rPrio }
        if lhs.id != rhs.id { return lhs.id < rhs.id }
        return renewalSemanticPrecedes(lhs, rhs)
    }

    /// 逐独立来源 `(productID, originalID, ownershipType)` 先按 ID 归并再按统一全序选出最新状态并收敛本地记录，
    /// 对内存记录与冷启动持久化来源统一先做完整版本核验再写墓碑/修改状态（R6 P1-3 / P1-4 / 新 P1-1 / 新 P1-2）。
    @discardableResult
    private func reconcileRecords(
        withStatusSnapshots snapshots: [VerifiedSubscriptionStatusSnapshot]
    ) -> [VerifiedSubscriptionStatusSnapshot] {
        let now = Date()
        syncSharedNamespaceCacheState(now: now)
        let previouslyRevokedIDs = revokedTransactionIDs
        let priorLedger = durability.getEntitlementLedger()
        var newlyRecordedChainWatermarks: [String: PurchaseCache.ChainNegativeWatermark] = [:]
        var touchedSnapshotIDs: Set<UInt64> = []

        var groupedBySource: [EntitlementSourceKey: [VerifiedSubscriptionStatusSnapshot]] = [:]
        for snap in snapshots {
            let sourceKey = EntitlementSourceKey(
                productID: snap.productID,
                originalID: snap.originalID,
                ownershipType: snap.ownershipType
            )
            groupedBySource[sourceKey, default: []].append(snap)
        }

        var revokedIDsFromStatus: Set<UInt64> = []
        var revokedMetaFromStatus: [UInt64: PurchaseCache.RevokedTransactionMeta] = [:]
        var effectiveWinningSnapshots: [VerifiedSubscriptionStatusSnapshot] = []
        var activeProductIDsFromStatus: Set<String> = []
        var inactiveProductIDsFromStatus: Set<String> = []
        var removedPersistedSourceKeys: Set<String> = []
        var newlyRecordedGraceDeadlines: [UInt64: PurchaseCache.GraceDeadlineRecord] = [:]
        var mutated = false

        for (sourceKey, sourceSnaps) in groupedBySource {
            // 阶段 1：先按交易 ID 归并；阶段 2：跨 ID 使用统一严格全序（R6 新 P2）。
            var perIDCollapsed: [UInt64: VerifiedSubscriptionStatusSnapshot] = [:]
            for snap in sourceSnaps {
                if let current = perIDCollapsed[snap.id] {
                    if sameIDSnapshotPrecedes(current, snap) {
                        perIDCollapsed[snap.id] = snap
                    }
                } else {
                    perIDCollapsed[snap.id] = snap
                }
            }

            // 收集有效撤销墓碑：仅对不严格早于同 ID 现有记录/持久化版本的撤销写墓碑（R6 P1-3）。
            for collapsed in perIDCollapsed.values where collapsed.renewalState == .revoked || collapsed.revocationDate != nil {
                let candidateVer: (id: UInt64?, purchaseDate: Date?, expirationDate: Date?, signedDate: Date?) = (
                    collapsed.id, collapsed.purchaseDate, collapsed.expirationDate, collapsed.signedDate
                )
                let blockedByNewerSameIDActive: Bool = {
                    guard let rec = activeEntitlementRecords[sourceKey], rec.id == collapsed.id else { return false }
                    return Self.isVersionStrictlyOlder(
                        candidateVer,
                        than: (rec.id, rec.purchaseDate, rec.expirationDate, rec.signedDate),
                        candidateIsRevocation: true
                    )
                }()
                let blockedByNewerSameIDPersisted: Bool = persistedSourceVersions.values.contains { entry in
                    guard entry.productID == collapsed.productID, entry.id == collapsed.id else { return false }
                    return Self.isVersionStrictlyOlder(
                        candidateVer,
                        than: (entry.id, entry.purchaseDate, entry.expirationDate, entry.signedDate),
                        candidateIsRevocation: true
                    )
                }
                let blockedByReversal: Bool = {
                    guard let revDate = revokedReversals[collapsed.id] else { return false }
                    return collapsed.signedDate.timeIntervalSince1970 <= revDate.timeIntervalSince1970 + Self.dateOrderingEpsilon
                }()
                if !blockedByNewerSameIDActive && !blockedByNewerSameIDPersisted && !blockedByReversal {
                    revokedIDsFromStatus.insert(collapsed.id)
                    let meta = PurchaseCache.RevokedTransactionMeta(
                        productID: collapsed.productID,
                        signedDate: collapsed.signedDate
                    )
                    if let existing = revokedMetaFromStatus[collapsed.id],
                       let es = existing.signedDate,
                       es >= collapsed.signedDate {
                        // keep newer
                    } else {
                        revokedMetaFromStatus[collapsed.id] = meta
                    }
                }
            }

            guard let winner = perIDCollapsed.values.max(by: { crossIDSnapshotPrecedes($0, $1) }) else { continue }
            touchedSnapshotIDs.insert(winner.id)

            let winnerRevokedInTombstone: Bool = {
                guard revokedTransactionIDs.contains(winner.id) || revokedIDsFromStatus.contains(winner.id) else { return false }
                let revokedSigned = revokedMetaFromStatus[winner.id]?.signedDate ?? revokedTransactionMeta[winner.id]?.signedDate
                if let revokedSigned {
                    return winner.signedDate <= revokedSigned
                }
                return true
            }()
            let isWinnerRevocation = winner.renewalState == .revoked || winner.revocationDate != nil || winnerRevokedInTombstone
            let isWinnerActive = (winner.renewalState == .subscribed || winner.renewalState == .inGracePeriod)
                && !winnerRevokedInTombstone
                && winner.renewalInfoVerified

            let candidateVersion: (id: UInt64?, purchaseDate: Date?, expirationDate: Date?, signedDate: Date?) = (
                winner.id, winner.purchaseDate, winner.expirationDate, winner.signedDate
            )

            // 对相同交易 (id, purchaseDate, expirationDate) 的非撤销组状态统一对称比较已验证续订证据签名版本，
            // 覆盖 .inGracePeriod、.expired、.inBillingRetryPeriod 与 .subscribed（R10 P0-1 / R9 P0-8）：
            // - 严格更新的续订签名（R2 > R1）即使伴随较旧 tx.signedDate（X1 < X2）也允许生效；
            // - 严格更旧的续订签名（R1 < R2）即使伴随相同或更新 tx.signedDate 也必须拒绝，防止迟到过期证据撤销更新宽限。
            enum SameTxRenewalEvidenceOrder {
                case notApplicable
                case strictlyNewer
                case strictlyOlder
                case equalOrUnordered
            }
            let compareVerifiedRenewalEvidenceForSameTx: (UInt64?, Date?, Date?, Date?, Date?) -> SameTxRenewalEvidenceOrder = { existingID, existingPurchase, existingExp, existingTxSigned, existingRenewalSig in
                guard !isWinnerRevocation,
                      winner.renewalInfoVerified,
                      let incomingRenewalSig = winner.renewalInfoSignedDate,
                      let existingID, existingID == winner.id,
                      Self.datesEqual(existingPurchase, winner.purchaseDate),
                      Self.datesEqual(existingExp, winner.expirationDate) else {
                    return .notApplicable
                }
                let publishedRenewalBaseline: Date? = (self.renewalMetadataTransactionID == winner.id)
                    ? self.renewalMetadataSignedDate
                    : nil
                let baselineSig = [existingRenewalSig, self.knownGraceDeadlines[winner.id]?.verifiedSignedDate, publishedRenewalBaseline]
                    .compactMap { $0 }
                    .max()
                if let baselineSig {
                    let diff = incomingRenewalSig.timeIntervalSince1970 - baselineSig.timeIntervalSince1970
                    if diff > Self.dateOrderingEpsilon {
                        return .strictlyNewer
                    } else if diff < -Self.dateOrderingEpsilon {
                        return .strictlyOlder
                    } else {
                        return .equalOrUnordered
                    }
                }
                // 尚无已验证续订基线时：.inGracePeriod 允许首次附着已验证宽限截止时间；
                // .expired / .inBillingRetryPeriod 仅在续订签名严格晚于既有交易签名时覆盖较旧 tx.signedDate。
                if winner.renewalState == .inGracePeriod {
                    return .strictlyNewer
                }
                if (winner.renewalState == .expired || winner.renewalState == .inBillingRetryPeriod),
                   let existingTxSigned,
                   incomingRenewalSig.timeIntervalSince1970 > existingTxSigned.timeIntervalSince1970 + Self.dateOrderingEpsilon {
                    return .strictlyNewer
                }
                return .equalOrUnordered
            }

            if let existingRec = activeEntitlementRecords[sourceKey] {
                let existingVersion: (id: UInt64?, purchaseDate: Date?, expirationDate: Date?, signedDate: Date?) = (
                    existingRec.id, existingRec.purchaseDate, existingRec.expirationDate, existingRec.signedDate
                )
                let renewalOrder = compareVerifiedRenewalEvidenceForSameTx(
                    existingRec.id, existingRec.purchaseDate, existingRec.expirationDate, existingRec.signedDate, existingRec.graceVerifiedSignedDate
                )
                if renewalOrder == .strictlyOlder {
                    continue
                }
                if Self.isVersionStrictlyOlder(candidateVersion, than: existingVersion, candidateIsRevocation: isWinnerRevocation)
                    && renewalOrder != .strictlyNewer {
                    continue
                }
            } else {
                let olderThanPersistedChain = persistedSourceVersions.values.contains { entry in
                    guard entry.productID == winner.productID else { return false }
                    let sameSource = (entry.id == winner.id)
                        || (entry.ownershipKind == sourceKey.ownershipKind && (entry.chainID == nil || entry.chainID == winner.originalID))
                    guard sameSource else { return false }
                    let renewalOrder = compareVerifiedRenewalEvidenceForSameTx(
                        entry.id, entry.purchaseDate, entry.expirationDate, entry.signedDate, entry.graceVerifiedSignedDate
                    )
                    if renewalOrder == .strictlyOlder {
                        return true
                    }
                    if renewalOrder == .strictlyNewer {
                        return false
                    }
                    return Self.isVersionStrictlyOlder(
                        candidateVersion,
                        than: (entry.id, entry.purchaseDate, entry.expirationDate, entry.signedDate),
                        candidateIsRevocation: isWinnerRevocation
                    )
                }
                if olderThanPersistedChain {
                    continue
                }
            }

            if isWinnerActive {
                var graceExpiredNow = false
                if winner.renewalState == .inGracePeriod {
                    let existingDeadline = knownGraceDeadlines[winner.id]
                    let observedAt = activeEntitlementRecords[sourceKey]?.graceObservedAt
                        ?? existingDeadline?.graceObservedAt
                        ?? now
                    let incomingDeadline = PurchaseCache.GraceDeadlineRecord(
                        graceObservedAt: observedAt,
                        gracePeriodExpirationDate: winner.gracePeriodExpirationDate,
                        verifiedSignedDate: winner.renewalInfoVerified ? (winner.renewalInfoSignedDate ?? winner.signedDate) : nil
                    )
                    // 经由带签名版本校验的 mergeGraceDeadline 合并，旧状态绝不得覆盖更新的已验证宽限截止时间（R8 P0-7 / R6 P1-4）。
                    let mergedDeadline = PurchaseCache.mergeGraceDeadline(
                        existing: existingDeadline,
                        incoming: incomingDeadline
                    )
                    let resolvedEnd = mergedDeadline.gracePeriodExpirationDate
                    let resolvedObserved = mergedDeadline.graceObservedAt ?? observedAt
                    let resolvedVerifiedSigned = mergedDeadline.verifiedSignedDate
                    if existingDeadline != mergedDeadline {
                        knownGraceDeadlines[winner.id] = mergedDeadline
                        newlyRecordedGraceDeadlines[winner.id] = mergedDeadline
                        mutated = true
                    }
                    if isGraceDeadlineExpired(graceObservedAt: resolvedObserved, gracePeriodExpirationDate: resolvedEnd, now: now) {
                        graceExpiredNow = true
                    }
                    // 严格按交易 ID 匹配才更新活跃记录或持久化来源的宽限字段，
                    // 防止同链新交易 ID（如 1612）的宽限截止时间与续订签名污染尚未替换的旧交易 1611（R11 P0-1C）。
                    if var rec = activeEntitlementRecords[sourceKey], rec.id == winner.id {
                        if !Self.datesEqual(rec.gracePeriodExpirationDate, resolvedEnd)
                            || !Self.datesEqual(rec.graceObservedAt, resolvedObserved)
                            || !Self.datesEqual(rec.graceVerifiedSignedDate, resolvedVerifiedSigned) {
                            rec.gracePeriodExpirationDate = resolvedEnd
                            rec.graceObservedAt = resolvedObserved
                            rec.graceVerifiedSignedDate = resolvedVerifiedSigned
                            activeEntitlementRecords[sourceKey] = rec
                            mutated = true
                        }
                    } else if activeEntitlementRecords[sourceKey] == nil {
                        // 冷启动仅有离线缓存记录时也同步更新同交易 ID 持久化来源的宽限截止时间与验证签名版本（R11 P0-1C / R8 P0-7）。
                        for (storageKey, entry) in persistedSourceVersions where entry.productID == winner.productID {
                            let sameTxID = (entry.id == winner.id)
                                || (entry.id == nil && entry.ownershipKind == sourceKey.ownershipKind && (entry.chainID == nil || entry.chainID == winner.originalID))
                            guard sameTxID else { continue }
                            let entryRenewalOrder = compareVerifiedRenewalEvidenceForSameTx(
                                entry.id, entry.purchaseDate, entry.expirationDate, entry.signedDate, entry.graceVerifiedSignedDate
                            )
                            if entryRenewalOrder == .strictlyOlder {
                                continue
                            }
                            if Self.isVersionStrictlyOlder(
                                candidateVersion,
                                than: (entry.id, entry.purchaseDate, entry.expirationDate, entry.signedDate),
                                candidateIsRevocation: false
                            ) && entryRenewalOrder != .strictlyNewer {
                                continue
                            }
                            let updated = PurchaseCache.PersistedSourceVersion(
                                productID: entry.productID,
                                ownershipKind: entry.ownershipKind,
                                chainID: entry.chainID,
                                id: entry.id ?? winner.id,
                                purchaseDate: entry.purchaseDate ?? winner.purchaseDate,
                                expirationDate: entry.expirationDate ?? winner.expirationDate,
                                signedDate: entry.signedDate ?? winner.signedDate,
                                graceObservedAt: resolvedObserved,
                                gracePeriodExpirationDate: resolvedEnd,
                                graceVerifiedSignedDate: resolvedVerifiedSigned,
                                lastVerifiedAt: entry.lastVerifiedAt
                            )
                            if updated != entry {
                                persistedSourceVersions[storageKey] = updated
                                mutated = true
                            }
                        }
                    }
                } else if winner.renewalState == .subscribed {
                    if var rec = activeEntitlementRecords[sourceKey],
                       rec.gracePeriodExpirationDate != nil || rec.graceVerifiedSignedDate != nil {
                        rec.gracePeriodExpirationDate = nil
                        rec.graceVerifiedSignedDate = nil
                        activeEntitlementRecords[sourceKey] = rec
                        mutated = true
                    }
                }

                if graceExpiredNow {
                    inactiveProductIDsFromStatus.insert(winner.productID)
                    if activeEntitlementRecords.removeValue(forKey: sourceKey) != nil {
                        mutated = true
                    }
                    for (storageKey, entry) in persistedSourceVersions where entry.productID == winner.productID {
                        if entry.id == winner.id || (entry.ownershipKind == sourceKey.ownershipKind && entry.chainID == winner.originalID) {
                            removedPersistedSourceKeys.insert(storageKey)
                            offlineCachedSources.remove(storageKey)
                        }
                    }
                } else {
                    activeProductIDsFromStatus.insert(winner.productID)
                    if isWinnerRevocation || winner.renewalState == .expired {
                    let wm = PurchaseCache.ChainNegativeWatermark(
                        productID: winner.productID,
                        ownershipKind: sourceKey.ownershipKind,
                        chainID: sourceKey.chainID,
                        id: winner.id,
                        purchaseDate: winner.purchaseDate,
                        expirationDate: winner.expirationDate,
                        signedDate: winner.signedDate,
                        kind: isWinnerRevocation ? .revoked : .expired
                    )
                    let mergedWM = PurchaseCache.newerChainNegativeWatermark(
                        existing: chainNegativeWatermarks[wm.storageKey],
                        incoming: wm
                    )
                    if chainNegativeWatermarks[wm.storageKey] != mergedWM {
                        chainNegativeWatermarks[wm.storageKey] = mergedWM
                        newlyRecordedChainWatermarks[wm.storageKey] = mergedWM
                        mutated = true
                    }
                }
                effectiveWinningSnapshots.append(winner)
                }
            } else {
                if !winner.renewalInfoVerified && !isWinnerRevocation {
                    continue
                }
                inactiveProductIDsFromStatus.insert(winner.productID)

                let matchingKeys = activeEntitlementRecords.compactMap { key, rec -> EntitlementSourceKey? in
                    guard rec.productType == .autoRenewable, rec.productID == winner.productID else { return nil }
                    let sameSource: Bool
                    if key == sourceKey {
                        sameSource = true
                    } else if let recID = rec.id, recID == winner.id {
                        sameSource = true
                    } else if rec.key.ownershipKind == sourceKey.ownershipKind
                                && (rec.originalID == nil || rec.originalID == winner.originalID) {
                        sameSource = true
                    } else {
                        sameSource = false
                    }
                    guard sameSource else { return nil }
                    let existingVersion: (id: UInt64?, purchaseDate: Date?, expirationDate: Date?, signedDate: Date?) = (
                        rec.id, rec.purchaseDate, rec.expirationDate, rec.signedDate
                    )
                    let renewalOrder = compareVerifiedRenewalEvidenceForSameTx(
                        rec.id, rec.purchaseDate, rec.expirationDate, rec.signedDate, rec.graceVerifiedSignedDate
                    )
                    if renewalOrder == .strictlyOlder {
                        return nil
                    }
                    if Self.isVersionStrictlyOlder(candidateVersion, than: existingVersion, candidateIsRevocation: isWinnerRevocation)
                        && renewalOrder != .strictlyNewer {
                        return nil
                    }
                    return key
                }
                for key in matchingKeys {
                    activeEntitlementRecords.removeValue(forKey: key)
                    mutated = true
                }

                for (storageKey, entry) in persistedSourceVersions where entry.productID == winner.productID {
                    let sameSource = (entry.id == winner.id)
                        || (entry.ownershipKind == sourceKey.ownershipKind && (entry.chainID == nil || entry.chainID == winner.originalID))
                    guard sameSource else { continue }
                    let entryRenewalOrder = compareVerifiedRenewalEvidenceForSameTx(
                        entry.id, entry.purchaseDate, entry.expirationDate, entry.signedDate, entry.graceVerifiedSignedDate
                    )
                    if entryRenewalOrder == .strictlyOlder {
                        continue
                    }
                    if !Self.isVersionStrictlyOlder(
                        candidateVersion,
                        than: (entry.id, entry.purchaseDate, entry.expirationDate, entry.signedDate),
                        candidateIsRevocation: isWinnerRevocation
                    ) || entryRenewalOrder == .strictlyNewer {
                        removedPersistedSourceKeys.insert(storageKey)
                        offlineCachedSources.remove(storageKey)
                    }
                }
                // 当已验证 .expired / .inBillingRetryPeriod 到达时（无论此前是否已有 knownGraceDeadlines），
                // 均持久化已验证的宽限终结记录与负水位线，阻止后续部分扫描将无宽限扣款重试误判为推断宽限（R11 P0-1B / R10 P0-1）。
                let isExpiredOrEndedBillingRetry = (winner.renewalState == .expired || winner.renewalState == .inBillingRetryPeriod)
                    && winner.renewalInfoVerified
                if isExpiredOrEndedBillingRetry {
                    let endedAt = min(winner.expirationDate ?? now, now)
                    let renewalSig = winner.renewalInfoSignedDate ?? winner.signedDate
                    let existingDeadline = knownGraceDeadlines[winner.id]
                    let endedDeadline = PurchaseCache.GraceDeadlineRecord(
                        graceObservedAt: existingDeadline?.graceObservedAt ?? endedAt,
                        gracePeriodExpirationDate: endedAt,
                        verifiedSignedDate: renewalSig
                    )
                    let mergedEnded = PurchaseCache.mergeGraceDeadline(existing: existingDeadline, incoming: endedDeadline)
                    if mergedEnded != existingDeadline {
                        knownGraceDeadlines[winner.id] = mergedEnded
                        newlyRecordedGraceDeadlines[winner.id] = mergedEnded
                        mutated = true
                    }
                }
                if isWinnerRevocation || winner.renewalState == .expired || (winner.renewalState == .inBillingRetryPeriod && winner.renewalInfoVerified && (winner.expirationDate.map { $0 <= now } ?? true)) {
                    let effectiveSignedDate: Date = {
                        if let rSig = winner.renewalInfoSignedDate, rSig > winner.signedDate {
                            return rSig
                        }
                        return winner.signedDate
                    }()
                    let wm = PurchaseCache.ChainNegativeWatermark(
                        productID: winner.productID,
                        ownershipKind: sourceKey.ownershipKind,
                        chainID: sourceKey.chainID,
                        id: winner.id,
                        purchaseDate: winner.purchaseDate,
                        expirationDate: winner.expirationDate,
                        signedDate: effectiveSignedDate,
                        kind: isWinnerRevocation ? .revoked : .expired
                    )
                    let mergedWM = PurchaseCache.newerChainNegativeWatermark(
                        existing: chainNegativeWatermarks[wm.storageKey],
                        incoming: wm
                    )
                    if chainNegativeWatermarks[wm.storageKey] != mergedWM {
                        chainNegativeWatermarks[wm.storageKey] = mergedWM
                        newlyRecordedChainWatermarks[wm.storageKey] = mergedWM
                        mutated = true
                    }
                }
                effectiveWinningSnapshots.append(winner)
            }
        }

        let trulyNewRevocations = revokedIDsFromStatus.subtracting(previouslyRevokedIDs)
        var metaUpdated = false
        if !revokedIDsFromStatus.isEmpty {
            revokedTransactionIDs.formUnion(revokedIDsFromStatus)
            for (id, incoming) in revokedMetaFromStatus {
                if let existing = revokedTransactionMeta[id],
                   let es = existing.signedDate,
                   let ns = incoming.signedDate,
                   es >= ns {
                    continue
                }
                revokedTransactionMeta[id] = incoming
                metaUpdated = true
            }
            if !trulyNewRevocations.isEmpty || metaUpdated {
                durability.recordRevokedTransactionMeta(revokedMetaFromStatus)
                durability.recordRevokedTransactionIDs(revokedIDsFromStatus)
            }
        }

        if !newlyRecordedGraceDeadlines.isEmpty {
            durability.recordKnownGraceDeadlines(newlyRecordedGraceDeadlines)
        }
        if !newlyRecordedChainWatermarks.isEmpty {
            durability.recordChainNegativeWatermarks(newlyRecordedChainWatermarks)
        }
        if !revokedIDsFromStatus.isEmpty {
            var clearedReversals: Set<UInt64> = []
            for id in revokedIDsFromStatus {
                if let revDate = revokedReversals[id] {
                    let metaSigned = revokedMetaFromStatus[id]?.signedDate
                    if let metaSigned, metaSigned.timeIntervalSince1970 > revDate.timeIntervalSince1970 + Self.dateOrderingEpsilon {
                        revokedReversals.removeValue(forKey: id)
                        clearedReversals.insert(id)
                    }
                }
            }
            if !clearedReversals.isEmpty {
                durability.removeRevokedReversals(clearedReversals)
            }
        }

        let remainingActiveProducts = Set(activeEntitlementRecords.values.compactMap { rec -> String? in
            isRecordExpired(rec, now: now) ? nil : rec.productID
        }).union(activeProductIDsFromStatus)
        let remainingPersistedProducts = Set(persistedSourceVersions.compactMap { storageKey, entry -> String? in
            if removedPersistedSourceKeys.contains(storageKey) { return nil }
            if let id = entry.id, revokedTransactionIDs.contains(id) { return nil }
            if isPersistedSourceGraceExpired(entry, now: now) { return nil }
            return entry.productID
        })
        let fullyInactiveProducts = inactiveProductIDsFromStatus
            .subtracting(remainingActiveProducts)
            .subtracting(remainingPersistedProducts)
        if !fullyInactiveProducts.isEmpty {
            let beforeOffline = offlineCachedSubscriptionIDs
            offlineCachedSubscriptionIDs.subtract(fullyInactiveProducts)
            if offlineCachedSubscriptionIDs != beforeOffline { mutated = true }

            let beforePurchased = purchasedProductIDs
            purchasedProductIDs.subtract(fullyInactiveProducts)
            if purchasedProductIDs != beforePurchased { mutated = true }
        }

        // 检查本批涉及交易是否有待修复义务，或原始 namespaceVersion 滞后于已写账本（R9 P1-3）。
        let hasPendingForTouched = touchedSnapshotIDs.contains { !(pendingPersistenceByID[$0] ?? []).isEmpty }
        let hasVersionLagOnDisk = (priorLedger?.namespaceVersion ?? 0) > durability.getRawNamespaceVersion()

        // 仅在存在真实状态变化、新撤销/新宽限截止时间/新链水位线或待修复持久化义务时才落盘与回读核验（R9 P1-3 / R8 P0-6 / P1-4）。
        if mutated || !trulyNewRevocations.isEmpty || !removedPersistedSourceKeys.isEmpty || !newlyRecordedGraceDeadlines.isEmpty || !newlyRecordedChainWatermarks.isEmpty || hasPendingForTouched || hasVersionLagOnDisk {
            if hasPendingForTouched {
                // 补写本批缺失的原始水位线与墓碑键，确保重复查询能够修复此前失败的分键（R9 P1-3）。
                if !chainNegativeWatermarks.isEmpty { durability.recordChainNegativeWatermarks(chainNegativeWatermarks) }
                if !revokedMetaFromStatus.isEmpty { durability.recordRevokedTransactionMeta(revokedMetaFromStatus) }
                if !revokedIDsFromStatus.isEmpty { durability.recordRevokedTransactionIDs(revokedIDsFromStatus) }
            }
            recomputeDerivedSubscriptionFields(now: now)
            writeLegacyLastValidPurchases(purchasedProductIDs)
            let clearedValidation = !entitlementHasActiveSubscription && offlineCachedSubscriptionIDs.isEmpty
            if clearedValidation {
                writeLegacyLastValidationTime(nil)
            }
            let expectedVersions = persistActiveSourceVersions(
                complete: false,
                keepUnpersisted: false,
                removedSourceKeys: removedPersistedSourceKeys
            )
            var statusFailedObligations: PendingPersistenceObligations = []
            let purchasesOK = purchaseCache.getLastValidPurchases() == purchasedProductIDs
            if !purchasesOK { statusFailedObligations.insert(.purchases) }
            let versionsOK = Self.persistedSourceVersionMapsEqual(durability.getRawActiveSourceVersions(), expectedVersions)
            if !versionsOK { statusFailedObligations.insert(.versions) }
            let rawRevokedIDs = durability.getRawRevokedTransactionIDs()
            let rawRevokedMeta = durability.getRawRevokedTransactionMeta()
            let tombstonesOK = revokedIDsFromStatus.isSubset(of: rawRevokedIDs)
                && revokedMetaFromStatus.allSatisfy { id, expected in
                    Self.revokedMetaSatisfies(stored: rawRevokedMeta[id], expected: expected)
                }
            if !tombstonesOK { statusFailedObligations.insert(.tombstones) }
            let validationOK = !clearedValidation || purchaseCache.getLastValidationTime() == nil
            if !validationOK { statusFailedObligations.insert(.validationTimeClear) }
            let rawWMs = durability.getRawChainNegativeWatermarks()
            let watermarksOK = newlyRecordedChainWatermarks.allSatisfy { key, expected in
                Self.chainWatermarkSatisfies(stored: rawWMs[key], expected: expected)
            } && (!hasPendingForTouched || chainNegativeWatermarks.allSatisfy { key, expected in
                Self.chainWatermarkSatisfies(stored: rawWMs[key], expected: expected)
            })
            if !watermarksOK { statusFailedObligations.insert(.watermarks) }

            let coreOK = purchasesOK && versionsOK && tombstonesOK && validationOK && watermarksOK
            let nextVersion = max(localNamespaceVersion, durability.getNamespaceVersion()) + 1
            let commitVersion = coreOK ? nextVersion : localNamespaceVersion
            // 统一从已确认账本继承验证时间，绝不吸收未提交成功的原始验证时间键（R8 P0-6）。
            let ledgerValidationTime = confirmedLedgerValidationTime(
                priorLedger: priorLedger,
                hasActiveOrOfflineSub: entitlementHasActiveSubscription || !offlineCachedSubscriptionIDs.isEmpty,
                wroteValidationDate: nil,
                clearedValidation: clearedValidation
            )
            let currentResetGen = max(durability.getResetGeneration(), priorLedger?.resetGeneration ?? 0)
            let expectedLedger = PurchaseCache.EntitlementLedger(
                namespaceVersion: commitVersion,
                snapshotEpoch: localSnapshotEpoch,
                purchases: Array(purchasedProductIDs).sorted(),
                hasExplicitLifetimeDecision: durability.hasExplicitLifetimeDecision || (priorLedger?.hasExplicitLifetimeDecision ?? false),
                hasLifetime: hasDurableLifetime(),
                sources: expectedVersions,
                revokedMeta: revokedTransactionMeta,
                knownGraceDeadlines: knownGraceDeadlines,
                lastSubscriptionValidationTime: ledgerValidationTime,
                chainNegativeWatermarks: chainNegativeWatermarks,
                revokedReversals: revokedReversals,
                upgradedTransactionIDs: Array(upgradedTransactionIDs).sorted(),
                resetGeneration: currentResetGen
            )
            durability.setEntitlementLedger(expectedLedger)
            // concrete PurchaseCache 与自定义缓存附属层均须精确回读账本与原始版本号（R8 P1-4）。
            let ledgerOK = Self.entitlementLedgerMatches(durability.getEntitlementLedger(), expected: expectedLedger)
            if !ledgerOK { statusFailedObligations.insert(.ledger) }
            var nsOK = false
            if coreOK && ledgerOK {
                durability.setNamespaceVersion(nextVersion)
                nsOK = durability.getRawNamespaceVersion() >= nextVersion
                if nsOK {
                    localNamespaceVersion = nextVersion
                    for key in activeEntitlementRecords.keys {
                        if var rec = activeEntitlementRecords[key] {
                            rec.observedAtNamespaceVersion = nextVersion
                            rec.isPersistedInSharedStore = true
                            activeEntitlementRecords[key] = rec
                        }
                    }
                } else {
                    statusFailedObligations.insert(.ledger)
                }
            }
            if coreOK && ledgerOK && nsOK {
                var cleared: PendingPersistenceObligations = [.purchases, .versions, .ledger, .tombstones, .watermarks]
                if clearedValidation || purchaseCache.getLastValidationTime() == nil {
                    cleared.insert(.validationTimeClear)
                }
                for txID in touchedSnapshotIDs {
                    if var existing = pendingPersistenceByID[txID] {
                        existing.subtract(cleared)
                        if existing.isEmpty {
                            pendingPersistenceByID.removeValue(forKey: txID)
                        } else {
                            pendingPersistenceByID[txID] = existing
                        }
                    }
                }
            } else {
                let obligations: PendingPersistenceObligations = statusFailedObligations.isEmpty ? [.ledger] : statusFailedObligations
                for txID in touchedSnapshotIDs {
                    pendingPersistenceByID[txID, default: []].formUnion(obligations)
                }
            }
            entitlementRevision += 1
            retireActiveRefreshForSupersedingMutation()
        }
        return effectiveWinningSnapshots
    }

    private func mapRenewalState(_ state: Product.SubscriptionInfo.RenewalState) -> RenewalState {
        switch state {
        case .subscribed:
            return .subscribed
        case .inGracePeriod:
            return .inGracePeriod
        case .inBillingRetryPeriod:
            return .inBillingRetryPeriod
        case .expired:
            return .expired
        case .revoked:
            return .revoked
        default:
            return .expired
        }
    }

    private func renewalStatePriority(_ state: RenewalState) -> Int {
        switch state {
        case .subscribed:
            return 5
        case .inGracePeriod:
            return 4
        case .inBillingRetryPeriod:
            return 3
        case .expired:
            return 2
        case .revoked:
            return 1
        }
    }

    // MARK: - Single-Flight Entitlement Refresh

    private func retireActiveRefreshForSupersedingMutation() {
        guard let existing = activeEntitlementRefresh else { return }
        activeEntitlementRefresh = nil
        lifecycle.setActiveRefresh(nil)
        existing.abandonAndCancel(superseded: true)
    }

    private static func collectEntitlements(
        from stream: CurrentEntitlementsStream,
        shouldAbort: @Sendable () -> Bool
    ) async throws -> (verified: [EntitlementTransaction], complete: Bool) {
        var verified: [EntitlementTransaction] = []
        var complete = true
        for await result in stream {
            if Task.isCancelled || shouldAbort() {
                throw CancellationError()
            }
            switch result.mapEntitlement() {
            case .success(let transaction):
                verified.append(transaction)
            case .failure:
                complete = false
            }
        }
        if Task.isCancelled || shouldAbort() {
            throw CancellationError()
        }
        return (verified, complete)
    }

    /// 供并发回归测试确定性观察在途共享刷新等待者数量（替代固定 sleep 猜测注册完成，R6 P2-4）。
    var activeRefreshWaiterCountForTesting: Int {
        activeEntitlementRefresh?.currentActiveWaiterCount ?? 0
    }

    private func acquireOrStartSharedRefresh(
        forceRestart: Bool,
        entryResetEpoch: Int
    ) -> SharedEntitlementRefresh {
        var supersededPrevious: SharedEntitlementRefresh? = nil
        if forceRestart, let existing = activeEntitlementRefresh {
            activeEntitlementRefresh = nil
            lifecycle.setActiveRefresh(nil)
            supersededPrevious = existing
        }

        let currentResetRegistryGeneration = NamespaceResetRegistry.shared.generation(for: config.namespace)
        if let existing = activeEntitlementRefresh {
            if existing.entryResetEpoch == entryResetEpoch
                && existing.entryResetRegistryGeneration == currentResetRegistryGeneration {
                if existing.registerWaiterIntent() {
                    return existing
                }
            } else {
                // 若既有共享扫描属于重置前代次，立刻终止旧扫描并由新请求独立建流，避免重置后新等待者加入注定取消的旧流（R10 P1-5）。
                activeEntitlementRefresh = nil
                lifecycle.setActiveRefresh(nil)
                existing.abandonAndCancel(superseded: false)
            }
        }

        // 在调用 currentEntitlements() 开流之前同步捕获扫描代次、已提交修订号、完整快照纪元、
        // 共享命名空间版本与进程内重置代数（R8 P0-4 / R6 P0-1 / P0-5）。
        scanRequestRevision += 1
        let assignedScanRevision = scanRequestRevision
        let entryCommittedRevision = entitlementRevision
        let entrySnapshotEpoch = durability.getSnapshotEpoch()
        let entryNamespaceVersion = durability.getNamespaceVersion()
        let entryResetRegistryGeneration = currentResetRegistryGeneration
        let created = SharedEntitlementRefresh(
            assignedScanRevision: assignedScanRevision,
            entryCommittedRevision: entryCommittedRevision,
            entryResetEpoch: entryResetEpoch,
            entrySnapshotEpoch: entrySnapshotEpoch,
            entryNamespaceVersion: entryNamespaceVersion,
            entryResetRegistryGeneration: entryResetRegistryGeneration
        )
        _ = created.registerWaiterIntent()
        let stream = storeKitService.currentEntitlements()
        activeEntitlementRefresh = created
        lifecycle.setActiveRefresh(created)

        // 先将 replacement 指向新 flight 再唤醒被取代的旧等待者，避免新 flight 已完成时旧等待者误开第三条流（test26 / P2-01）。
        if let supersededPrevious {
            supersededPrevious.setReplacement(created)
            supersededPrevious.abandonAndCancel(superseded: true)
        }

        // 流收集在静态函数中执行，挂起期间不强持有 self，保证释放外部引用后可立即 deinit（P2-02）。
        let worker = Task { [weak self, created] in
            let collected: Result<(verified: [EntitlementTransaction], complete: Bool), Error>
            do {
                let data = try await Self.collectEntitlements(from: stream) {
                    created.isAbandoned
                }
                collected = .success(data)
            } catch {
                collected = .failure(error)
            }

            let beforeCommitHook: (@Sendable () async -> Void)? = await MainActor.run {
                self?.testBeforeSharedRefreshCommitHook
            }
            if let beforeCommitHook {
                await beforeCommitHook()
            }

            await MainActor.run {
                guard let self else {
                    created.finish(with: .failure(CancellationError()))
                    return
                }
                if self.activeEntitlementRefresh === created {
                    self.activeEntitlementRefresh = nil
                    self.lifecycle.setActiveRefresh(nil)
                }
                let finalResult: Result<Void, Error>
                switch collected {
                case .failure(let error):
                    finalResult = .failure(error)
                case .success(let payload):
                    // 提交前原子核验：resetEpoch、本地已提交修订号、扫描请求版本、共享快照纪元、
                    // 共享命名空间版本与进程内重置代数（R8 P0-4 / R6 P0-1 / P0-5）。
                    let epochChanged = self.durability.getSnapshotEpoch() != created.entrySnapshotEpoch
                    let namespaceChanged = self.durability.getNamespaceVersion() != created.entryNamespaceVersion
                    let resetRegistryChanged = NamespaceResetRegistry.shared.generation(for: self.config.namespace) != created.entryResetRegistryGeneration
                    if self.resetEpoch != created.entryResetEpoch || resetRegistryChanged {
                        finalResult = .failure(CancellationError())
                    } else if self.entitlementRevision != created.entryCommittedRevision
                        || self.scanRequestRevision != created.assignedScanRevision
                        || epochChanged
                        || namespaceChanged {
                        // 采集期间有另一本地变更或跨 manager 提交：标记 superseded 以便等待者重新采集新鲜快照（R6 P0-1）。
                        created.markSuperseded()
                        finalResult = .failure(CancellationError())
                    } else if !created.tryBeginCommit() {
                        finalResult = .failure(CancellationError())
                    } else {
                        do {
                            _ = try self.applyEntitlements(
                                payload.verified,
                                complete: payload.complete,
                                currentSnapshot: true
                            )
                            finalResult = payload.complete
                                ? .success(())
                                : .failure(StoreError.failedVerification)
                        } catch {
                            finalResult = .failure(error)
                        }
                    }
                }
                created.finish(with: finalResult)
                self.testOnSharedRefreshWorkerFinished?()
            }
        }
        created.setTask(worker)
        return created
    }

    private final class WeakManagerRef: @unchecked Sendable {
        weak var value: StoreKitManager?
        init(_ value: StoreKitManager?) { self.value = value }
    }

    private nonisolated static func awaitSharedRefresh(
        _ refresh: SharedEntitlementRefresh,
        ownerRef: WeakManagerRef
    ) async throws {
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                refresh.attachContinuation(waiterID, continuation: continuation)
            }
        } onCancel: {
            let becameAbandoned = refresh.cancelWaiter(waiterID)
            if becameAbandoned {
                Task { @MainActor [ownerRef, weak refresh] in
                    guard let owner = ownerRef.value, let refresh else { return }
                    if owner.activeEntitlementRefresh === refresh {
                        owner.activeEntitlementRefresh = nil
                        owner.lifecycle.setActiveRefresh(nil)
                    }
                }
            }
        }
    }

    /// 原子协调任务取消与单飞等待者注册，消除 `Task.checkCancellation()` 与 `withTaskCancellationHandler` 之间的窗口（R7 P1-8）。
    private final class WaiterCancellationGate: @unchecked Sendable {
        let waiterID = UUID()
        private let lock = NSLock()
        private var cancelled = false
        private var attachedRefresh: SharedEntitlementRefresh?

        var isCancelled: Bool { lock.withLock { cancelled } }

        func attach(_ refresh: SharedEntitlementRefresh) -> Bool {
            lock.withLock {
                if cancelled { return false }
                attachedRefresh = refresh
                return true
            }
        }

        func cancel() -> (refresh: SharedEntitlementRefresh, becameAbandoned: Bool)? {
            let target: SharedEntitlementRefresh? = lock.withLock {
                cancelled = true
                let r = attachedRefresh
                attachedRefresh = nil
                return r
            }
            guard let target else { return nil }
            let becameAbandoned = target.cancelWaiter(waiterID)
            return (target, becameAbandoned)
        }
    }

    /// 共用弱引用单飞等待与替代跟随循环：供启动、显式恢复、前台通知与定时退款检查统一使用，
    /// 原子协调取消与等待者注册（R7 P1-8），在整个跟随周期核验跨实例共享重置代数（R9 P1-4），
    /// 并在替代扫描被他方普通取消时自动重新获取新鲜扫描（R7 P1-9）。
    private nonisolated static func runSharedRefreshFollowingSupersede(
        ownerRef: WeakManagerRef,
        forceRestart: Bool,
        entryResetEpoch: Int
    ) async throws {
        let entryResetRegistryGen: UInt64? = await MainActor.run {
            guard let owner = ownerRef.value, owner.resetEpoch == entryResetEpoch else { return nil }
            return NamespaceResetRegistry.shared.generation(for: owner.config.namespace)
        }
        guard let entryResetRegistryGen else { throw CancellationError() }

        var shouldForceRestart = forceRestart
        var pendingReplacement: SharedEntitlementRefresh? = nil

        while true {
            try Task.checkCancellation()
            let forceNow = shouldForceRestart
            shouldForceRestart = false

            enum AcquireAction {
                case wait(SharedEntitlementRefresh)
                case doneSuccess
                case doneError(Error)
                case followNext(SharedEntitlementRefresh?)
            }

            let candidate = pendingReplacement
            pendingReplacement = nil
            let gate = WaiterCancellationGate()

            enum IterationOutcome {
                case completed
                case follow(SharedEntitlementRefresh?)
            }

            let outcome: IterationOutcome = try await withTaskCancellationHandler {
                let preAttachHook: (@Sendable () async -> Void)? = await MainActor.run {
                    ownerRef.value?.testBeforeSharedRefreshAttachHook
                }
                if let preAttachHook {
                    await preAttachHook()
                }
                let action: AcquireAction = await MainActor.run {
                    guard !Task.isCancelled, !gate.isCancelled,
                          let owner = ownerRef.value,
                          owner.resetEpoch == entryResetEpoch,
                          NamespaceResetRegistry.shared.generation(for: owner.config.namespace) == entryResetRegistryGen else {
                        return .doneError(CancellationError())
                    }
                    let attachOrRollback: (SharedEntitlementRefresh) -> AcquireAction = { refresh in
                        owner.testAfterSharedRefreshIntentBeforeAttachHook?()
                        guard gate.attach(refresh) else {
                            let abandoned = refresh.cancelWaiter(gate.waiterID)
                            if abandoned && owner.activeEntitlementRefresh === refresh {
                                owner.activeEntitlementRefresh = nil
                                owner.lifecycle.setActiveRefresh(nil)
                            }
                            return .doneError(CancellationError())
                        }
                        return .wait(refresh)
                    }
                    if let candidate {
                        var next = candidate
                        while next.isSuperseded, let newer = next.replacement {
                            next = newer
                        }
                        if let done = next.completedResultSnapshot {
                            switch done {
                            case .success:
                                return .doneSuccess
                            case .failure(let err):
                                if !(err is CancellationError) { return .doneError(err) }
                                if next.isSuperseded
                                    && owner.resetEpoch == entryResetEpoch
                                    && NamespaceResetRegistry.shared.generation(for: owner.config.namespace) == entryResetRegistryGen {
                                    return .followNext(next.replacement)
                                }
                                // 再次确认未发生跨实例共享重置后，才为被他方普通取消的替代扫描重新获取新鲜扫描（R9 P1-4 / R7 P1-9）。
                                guard owner.resetEpoch == entryResetEpoch,
                                      NamespaceResetRegistry.shared.generation(for: owner.config.namespace) == entryResetRegistryGen else {
                                    return .doneError(CancellationError())
                                }
                                let fresh = owner.acquireOrStartSharedRefresh(forceRestart: false, entryResetEpoch: entryResetEpoch)
                                return attachOrRollback(fresh)
                            }
                        }
                        if next.entryResetEpoch == entryResetEpoch,
                           next.entryResetRegistryGeneration == entryResetRegistryGen,
                           next.registerWaiterIntent() {
                            return attachOrRollback(next)
                        }
                        let fresh = owner.acquireOrStartSharedRefresh(forceRestart: false, entryResetEpoch: entryResetEpoch)
                        return attachOrRollback(fresh)
                    } else {
                        let fresh = owner.acquireOrStartSharedRefresh(forceRestart: forceNow, entryResetEpoch: entryResetEpoch)
                        return attachOrRollback(fresh)
                    }
                }

                let refresh: SharedEntitlementRefresh
                switch action {
                case .doneSuccess:
                    return .completed
                case .doneError(let err):
                    throw err
                case .followNext(let nextCandidate):
                    return .follow(nextCandidate)
                case .wait(let r):
                    refresh = r
                }

                do {
                    try await withCheckedThrowingContinuation { continuation in
                        refresh.attachContinuation(gate.waiterID, continuation: continuation)
                    }
                    return .completed
                } catch is CancellationError {
                    if Task.isCancelled || gate.isCancelled {
                        throw CancellationError()
                    }
                    let canContinue: Bool = await MainActor.run {
                        guard let owner = ownerRef.value else { return false }
                        return refresh.isSuperseded
                            && owner.resetEpoch == entryResetEpoch
                            && NamespaceResetRegistry.shared.generation(for: owner.config.namespace) == entryResetRegistryGen
                    }
                    guard canContinue else {
                        throw CancellationError()
                    }
                    return .follow(refresh.replacement)
                }
            } onCancel: {
                if let result = gate.cancel(), result.becameAbandoned {
                    let refresh = result.refresh
                    Task { @MainActor [ownerRef, weak refresh] in
                        guard let owner = ownerRef.value, let refresh else { return }
                        if owner.activeEntitlementRefresh === refresh {
                            owner.activeEntitlementRefresh = nil
                            owner.lifecycle.setActiveRefresh(nil)
                        }
                    }
                }
            }

            switch outcome {
            case .completed:
                return
            case .follow(let nextCandidate):
                let preFollowHook: (@Sendable () async -> Void)? = await MainActor.run {
                    ownerRef.value?.testBeforeSharedRefreshFollowHook
                }
                if let preFollowHook {
                    await preFollowHook()
                }
                pendingReplacement = nextCandidate
                continue
            }
        }
    }

    private func updateUserPurchases(forceRestart: Bool = false) async throws {
        try await Self.runSharedRefreshFollowingSupersede(
            ownerRef: WeakManagerRef(self),
            forceRestart: forceRestart,
            entryResetEpoch: resetEpoch
        )
    }

    private struct UncheckedBox<Value>: @unchecked Sendable {
        let value: Value
    }

    nonisolated func refreshEntitlements<S: AsyncSequence>(from stream: S) async throws
    where S.Element == Result<EntitlementTransaction, Error> {
        try Task.checkCancellation()
        let (entryResetEpoch, entryCommittedRevision, entryScanRevision, entrySnapshotEpoch, entryNamespaceVersion, entryResetRegistryGen) = await MainActor.run {
            let epoch = self.resetEpoch
            self.scanRequestRevision += 1
            return (
                epoch,
                self.entitlementRevision,
                self.scanRequestRevision,
                self.durability.getSnapshotEpoch(),
                self.durability.getNamespaceVersion(),
                NamespaceResetRegistry.shared.generation(for: self.config.namespace)
            )
        }
        var verified: [EntitlementTransaction] = []
        var complete = true
        for try await result in stream {
            try Task.checkCancellation()
            switch result {
            case .success(let transaction): verified.append(transaction)
            case .failure: complete = false
            }
        }
        try Task.checkCancellation()
        let finalVerified = verified
        let finalComplete = complete
        try await MainActor.run {
            try Task.checkCancellation()
            guard self.resetEpoch == entryResetEpoch,
                  entryCommittedRevision == self.entitlementRevision,
                  entryScanRevision == self.scanRequestRevision,
                  self.durability.getSnapshotEpoch() == entrySnapshotEpoch,
                  self.durability.getNamespaceVersion() == entryNamespaceVersion,
                  NamespaceResetRegistry.shared.generation(for: self.config.namespace) == entryResetRegistryGen else {
                throw CancellationError()
            }
            _ = try self.applyEntitlements(finalVerified, complete: finalComplete, currentSnapshot: true)
            // A partial result may add verified rights, but cannot prove other rights absent.
            if !finalComplete { throw StoreError.failedVerification }
        }
    }

    private func activeZeroPriceLifetimeProductIDs(
        from records: [EntitlementSourceKey: EntitlementRecord],
        now: Date
    ) -> Set<String> {
        Set(records.values.compactMap { rec -> String? in
            rec.productType == .nonConsumable && rec.isZeroPriceLifetime && !isRecordExpired(rec, now: now)
                ? rec.productID
                : nil
        })
    }

    // MARK: - Entitlement Application & Reconciliation

    private func supports(_ item: EntitlementTransaction) -> Bool {
        guard !item.productID.isEmpty else { return false }
        switch item.productType {
        case .autoRenewable:
            return subscriptionProductIDSet.contains(item.productID)
        case .nonConsumable:
            return lifetimeProductIDSet.contains(item.productID)
        default:
            return false
        }
    }

    private static func isNegativeEntitlement(
        _ item: EntitlementTransaction,
        currentSnapshot: Bool,
        now: Date
    ) -> Bool {
        let expired = item.expirationDate.map { $0 <= now } ?? false
        return item.revocationDate != nil || item.isUpgraded || (!currentSnapshot && expired)
    }

    private static func batchSortKey(
        for item: EntitlementTransaction,
        currentSnapshot: Bool,
        now: Date
    ) -> BatchSortKey {
        let pTime = item.purchaseDate?.timeIntervalSince1970
        let eTime = item.expirationDate?.timeIntervalSince1970
        let sTime = item.signedDate?.timeIntervalSince1970
        let rank: Int
        if item.revocationDate != nil {
            rank = 3
        } else if item.isUpgraded {
            rank = 2
        } else if isNegativeEntitlement(item, currentSnapshot: currentSnapshot, now: now) {
            rank = 0
        } else {
            rank = 1
        }
        return BatchSortKey(
            hasPurchaseDate: (pTime?.isFinite == true) ? 1 : 0,
            purchaseTime: (pTime?.isFinite == true) ? pTime! : 0,
            hasExpirationDate: (eTime?.isFinite == true) ? 1 : 0,
            expirationTime: (eTime?.isFinite == true) ? eTime! : 0,
            hasSignedDate: (sTime?.isFinite == true) ? 1 : 0,
            signedTime: (sTime?.isFinite == true) ? sTime! : 0,
            hasID: item.id != nil ? 1 : 0,
            idValue: item.id ?? 0,
            precedenceRank: rank
        )
    }

    private static func datesEqual(_ lhs: Date?, _ rhs: Date?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil):
            return true
        case (let l?, let r?):
            return abs(l.timeIntervalSince1970 - r.timeIntervalSince1970) <= dateOrderingEpsilon
        default:
            return false
        }
    }

    private static func revokedMetaSatisfies(
        stored: PurchaseCache.RevokedTransactionMeta?,
        expected: PurchaseCache.RevokedTransactionMeta
    ) -> Bool {
        guard let stored, stored.productID == expected.productID else { return false }
        if let expSigned = expected.signedDate {
            guard let storedSigned = stored.signedDate else { return false }
            return storedSigned.timeIntervalSince1970 >= expSigned.timeIntervalSince1970 - dateOrderingEpsilon
        }
        return true
    }

    private static func chainWatermarkSatisfies(
        stored: PurchaseCache.ChainNegativeWatermark?,
        expected: PurchaseCache.ChainNegativeWatermark
    ) -> Bool {
        guard let stored,
              stored.productID == expected.productID,
              stored.ownershipKind == expected.ownershipKind,
              stored.chainID == expected.chainID else { return false }
        let merged = PurchaseCache.newerChainNegativeWatermark(existing: stored, incoming: expected)
        return merged.id == stored.id
            && datesEqual(merged.purchaseDate, stored.purchaseDate)
            && datesEqual(merged.expirationDate, stored.expirationDate)
            && datesEqual(merged.signedDate, stored.signedDate)
            && stored.kind.precedence >= expected.kind.precedence
    }

    private static func persistedSourceVersionMatches(
        _ stored: PurchaseCache.PersistedSourceVersion?,
        expected: PurchaseCache.PersistedSourceVersion
    ) -> Bool {
        guard let stored else { return false }
        return stored.productID == expected.productID
            && stored.ownershipKind == expected.ownershipKind
            && stored.chainID == expected.chainID
            && stored.id == expected.id
            && datesEqual(stored.purchaseDate, expected.purchaseDate)
            && datesEqual(stored.expirationDate, expected.expirationDate)
            && datesEqual(stored.signedDate, expected.signedDate)
            && datesEqual(stored.graceObservedAt, expected.graceObservedAt)
            && datesEqual(stored.gracePeriodExpirationDate, expected.gracePeriodExpirationDate)
            && datesEqual(stored.graceVerifiedSignedDate, expected.graceVerifiedSignedDate)
            && datesEqual(stored.lastVerifiedAt, expected.lastVerifiedAt)
    }

    private static func persistedSourceVersionMapsEqual(
        _ stored: [String: PurchaseCache.PersistedSourceVersion],
        _ expected: [String: PurchaseCache.PersistedSourceVersion]
    ) -> Bool {
        guard stored.count == expected.count else { return false }
        for (key, exp) in expected {
            guard persistedSourceVersionMatches(stored[key], expected: exp) else { return false }
        }
        return true
    }

    private static func entitlementLedgerMatches(
        _ stored: PurchaseCache.EntitlementLedger?,
        expected: PurchaseCache.EntitlementLedger
    ) -> Bool {
        guard let stored else { return false }
        guard stored.namespaceVersion == expected.namespaceVersion,
              stored.snapshotEpoch == expected.snapshotEpoch,
              stored.purchases == expected.purchases,
              stored.hasExplicitLifetimeDecision == expected.hasExplicitLifetimeDecision,
              stored.hasLifetime == expected.hasLifetime,
              datesEqual(stored.lastSubscriptionValidationTime, expected.lastSubscriptionValidationTime),
              persistedSourceVersionMapsEqual(stored.sources, expected.sources),
              stored.revokedMeta.count == expected.revokedMeta.count,
              stored.knownGraceDeadlines.count == expected.knownGraceDeadlines.count,
              stored.chainNegativeWatermarks.count == expected.chainNegativeWatermarks.count,
              stored.revokedReversals.count == expected.revokedReversals.count,
              stored.upgradedTransactionIDs == expected.upgradedTransactionIDs,
              stored.resetGeneration == expected.resetGeneration else {
            return false
        }
        for (id, expMeta) in expected.revokedMeta {
            guard let stMeta = stored.revokedMeta[id],
                  stMeta.productID == expMeta.productID,
                  datesEqual(stMeta.signedDate, expMeta.signedDate) else { return false }
        }
        for (id, expGrace) in expected.knownGraceDeadlines {
            guard let stGrace = stored.knownGraceDeadlines[id],
                  datesEqual(stGrace.graceObservedAt, expGrace.graceObservedAt),
                  datesEqual(stGrace.gracePeriodExpirationDate, expGrace.gracePeriodExpirationDate),
                  datesEqual(stGrace.verifiedSignedDate, expGrace.verifiedSignedDate) else { return false }
        }
        for (key, expWM) in expected.chainNegativeWatermarks {
            guard let stWM = stored.chainNegativeWatermarks[key],
                  stWM.productID == expWM.productID,
                  stWM.ownershipKind == expWM.ownershipKind,
                  stWM.chainID == expWM.chainID,
                  stWM.id == expWM.id,
                  stWM.kind == expWM.kind,
                  datesEqual(stWM.purchaseDate, expWM.purchaseDate),
                  datesEqual(stWM.expirationDate, expWM.expirationDate),
                  datesEqual(stWM.signedDate, expWM.signedDate) else { return false }
        }
        for (id, expRevDate) in expected.revokedReversals {
            guard let stRevDate = stored.revokedReversals[id],
                  datesEqual(stRevDate, expRevDate) else { return false }
        }
        return true
    }

    private func writeLegacyLastValidPurchases(_ purchases: Set<String>) {
        if let concrete = purchaseCache as? PurchaseCache {
            concrete.setLastValidPurchasesRaw(purchases)
        } else {
            purchaseCache.setLastValidPurchases(purchases)
        }
    }

    private func writeLegacyLifetimeEntitlement(_ entitlement: Bool) {
        if let concrete = purchaseCache as? PurchaseCache {
            concrete.setLifetimeEntitlementRaw(entitlement)
        } else {
            purchaseCache.setLifetimeEntitlement(entitlement)
        }
    }

    private func writeLegacyLastValidationTime(_ date: Date?) {
        if let concrete = purchaseCache as? PurchaseCache {
            concrete.setLastValidationTimeRaw(date)
        } else {
            purchaseCache.setLastValidationTime(date)
        }
    }

    /// 仅根据可信时间字段（purchaseDate / expirationDate / signedDate）判断严格更旧，
    /// 不再将无时间语义保证的 `Transaction.id` 数值大小当作先后顺序（P1-07）；
    /// 同 ID 下若非撤销状态，仍比较时间字段，防止旧的 `.expired` 状态覆盖同 ID 更新的延长到期时间（R5 P1-2）。
    /// 容忍 `Date` 在 `timeIntervalSince1970` 字符串化与 `JSONEncoder` 往返中的亚微秒（1 ULP ≈ 2.4e-7s）舍入误差，
    /// 避免同一时间戳被误判为严格先后关系。
    private static let dateOrderingEpsilon: TimeInterval = 1e-5

    private static func isVersionStrictlyOlder(
        _ candidate: (id: UInt64?, purchaseDate: Date?, expirationDate: Date?, signedDate: Date?),
        than existing: (id: UInt64?, purchaseDate: Date?, expirationDate: Date?, signedDate: Date?),
        candidateIsRevocation: Bool = false
    ) -> Bool {
        let eps = dateOrderingEpsilon
        if let cid = candidate.id, let eid = existing.id, cid == eid {
            if candidateIsRevocation {
                if let cs = candidate.signedDate, let es = existing.signedDate,
                   abs(cs.timeIntervalSince1970 - es.timeIntervalSince1970) > eps {
                    return cs < es
                }
                return false
            }
            if let cp = candidate.purchaseDate, let ep = existing.purchaseDate,
               abs(cp.timeIntervalSince1970 - ep.timeIntervalSince1970) > eps {
                return cp < ep
            }
            if let ce = candidate.expirationDate, let ee = existing.expirationDate,
               abs(ce.timeIntervalSince1970 - ee.timeIntervalSince1970) > eps {
                return ce < ee
            }
            if let cs = candidate.signedDate, let es = existing.signedDate,
               abs(cs.timeIntervalSince1970 - es.timeIntervalSince1970) > eps {
                return cs < es
            }
            return false
        }
        if let cp = candidate.purchaseDate, let ep = existing.purchaseDate,
           abs(cp.timeIntervalSince1970 - ep.timeIntervalSince1970) > eps {
            return cp < ep
        }
        if let ce = candidate.expirationDate, let ee = existing.expirationDate,
           abs(ce.timeIntervalSince1970 - ee.timeIntervalSince1970) > eps {
            return ce < ee
        }
        if let cs = candidate.signedDate, let es = existing.signedDate,
           abs(cs.timeIntervalSince1970 - es.timeIntervalSince1970) > eps {
            return cs < es
        }
        return false
    }

    private static func isStrictlyOlder(
        _ candidate: EntitlementTransaction,
        than existing: (id: UInt64?, purchaseDate: Date?, expirationDate: Date?, signedDate: Date?)
    ) -> Bool {
        isVersionStrictlyOlder(
            (candidate.id, candidate.purchaseDate, candidate.expirationDate, candidate.signedDate),
            than: existing,
            candidateIsRevocation: candidate.revocationDate != nil
        )
    }

    private static func recordPrecedes(_ lhs: EntitlementRecord, _ rhs: EntitlementRecord) -> Bool {
        let lExp = lhs.expirationDate?.timeIntervalSince1970 ?? -.infinity
        let rExp = rhs.expirationDate?.timeIntervalSince1970 ?? -.infinity
        if lExp != rExp { return lExp < rExp }
        let lPur = lhs.purchaseDate?.timeIntervalSince1970 ?? -.infinity
        let rPur = rhs.purchaseDate?.timeIntervalSince1970 ?? -.infinity
        if lPur != rPur { return lPur < rPur }
        if lhs.productID != rhs.productID { return lhs.productID < rhs.productID }
        return (lhs.id ?? 0) < (rhs.id ?? 0)
    }

    private func isRecordExpired(_ record: EntitlementRecord, now: Date) -> Bool {
        guard record.productType == .autoRenewable else { return false }
        if record.provenByCurrentEntitlements {
            let merged = resolvedGraceDeadline(
                graceObservedAt: record.graceObservedAt,
                gracePeriodExpirationDate: record.gracePeriodExpirationDate,
                graceVerifiedSignedDate: record.graceVerifiedSignedDate,
                transactionID: record.id
            )
            return isGraceDeadlineExpired(
                graceObservedAt: merged.graceObservedAt,
                gracePeriodExpirationDate: merged.gracePeriodExpirationDate,
                now: now
            )
        }
        if let exp = record.expirationDate, exp <= now {
            return true
        }
        return false
    }

    private func pruneExpiredNonGraceRecords(now: Date) {
        syncSharedNamespaceCacheState(now: now)
        let expiredKeys = activeEntitlementRecords.compactMap { key, record -> EntitlementSourceKey? in
            isRecordExpired(record, now: now) ? key : nil
        }
        guard !expiredKeys.isEmpty else { return }
        let preservedLifetime = lifetimePurchases(from: purchasedProductIDs)
        for key in expiredKeys {
            activeEntitlementRecords.removeValue(forKey: key)
        }
        recomputeDerivedSubscriptionFields(now: now)
        let activeProductIDs = Set(activeEntitlementRecords.values.map(\.productID))
        purchasedProductIDs = activeProductIDs.union(offlineCachedSubscriptionIDs).union(preservedLifetime)
        purchaseCache.setLastValidPurchases(purchasedProductIDs)

        if !entitlementHasActiveSubscription {
            if subscriptionGroupStatus == .subscribed || subscriptionGroupStatus == .inGracePeriod {
                subscriptionGroupStatus = .expired
            }
            renewalInfoVerified = false
            entitlementWillAutoRenew = true
            // 最后一个有效订阅消失时独立清理验证时间（不因同时持有终身买断而残留，R5 新 P1-2）。
            if offlineCachedSubscriptionIDs.isEmpty {
                purchaseCache.setLastValidationTime(nil)
            }
        }
        let facts = EntitlementFacts(
            hasActiveSubscription: entitlementHasActiveSubscription,
            hasLifetime: !preservedLifetime.isEmpty,
            isTrial: entitlementIsTrial,
            willAutoRenew: resolvedWillAutoRenew(hasActiveSubscription: entitlementHasActiveSubscription),
            hadSubscriptionHistory: hadSubscriptionHistory(),
            renewalState: subscriptionGroupStatus,
            hasOfflineEvidence: hasOfflineEvidence()
        )
        userStatus = EntitlementStateResolver.userStatus(from: facts)
        saveCachedUserStatus()
    }

    private func recomputeDerivedSubscriptionFields(now: Date) {
        let activeSubscriptionRecords = activeEntitlementRecords.values.filter { record in
            record.productType == .autoRenewable && !isRecordExpired(record, now: now)
        }
        let bestSubscriptionRecord = activeSubscriptionRecords.max { Self.recordPrecedes($0, $1) }
        entitlementHasActiveSubscription = !activeSubscriptionRecords.isEmpty
        activeTransaction = bestSubscriptionRecord?.transaction
            ?? activeSubscriptionRecords.compactMap(\.transaction).last
        if entitlementHasActiveSubscription {
            entitlementIsTrial = bestSubscriptionRecord?.isTrial
                ?? activeSubscriptionRecords.contains(where: \.isTrial)
            // 若主要有效订阅来源已替换为不同来源/交易 ID，立即清除旧订阅的已验证续订意图与宽限组状态（R9 P1-5）。
            if renewalInfoVerified,
               let best = bestSubscriptionRecord,
               (renewalMetadataSourceKey != best.key || renewalMetadataTransactionID != best.id) {
                renewalInfoVerified = false
                entitlementWillAutoRenew = true
                renewalMetadataSourceKey = nil
                renewalMetadataTransactionID = nil
                if subscriptionGroupStatus == .inGracePeriod && !best.provenByCurrentEntitlements {
                    subscriptionGroupStatus = .subscribed
                }
            }
        } else {
            entitlementIsTrial = false
        }
    }

    @discardableResult
    private func persistActiveSourceVersions(
        complete: Bool = false,
        keepUnpersisted: Bool = false,
        removedSourceKeys: Set<String> = []
    ) -> [String: PurchaseCache.PersistedSourceVersion] {
        var versions: [String: PurchaseCache.PersistedSourceVersion] = [:]
        if !complete {
            // 仅增量更新允许保留未触达的冷启动未撤销来源（P1-1），以及写入失败时保留已撤销来源以便重启识别；
            // 完整权威快照必须以本次有效来源集合整体替换，彻底清除已消失的来源（R4 P0-1）。
            for (storageKey, entry) in persistedSourceVersions {
                let isKnownRevoked = entry.id.map { revokedTransactionIDs.contains($0) } ?? false
                if removedSourceKeys.contains(storageKey) {
                    if keepUnpersisted && isKnownRevoked {
                        versions[storageKey] = entry
                    }
                    continue
                }
                if (purchasedProductIDs.contains(entry.productID) && !isKnownRevoked)
                    || (keepUnpersisted && isKnownRevoked) {
                    versions[storageKey] = entry
                }
            }
        }
        let now = Date()
        for record in activeEntitlementRecords.values where !isRecordExpired(record, now: now) {
            var graceObserved = record.graceObservedAt
            var graceEnd = record.gracePeriodExpirationDate
            var graceVerifiedSigned = record.graceVerifiedSignedDate
            // 统一经由带 renewalInfo.signedDate 版本的 mergeGraceDeadline 合并，
            // 避免旧内存宽限记录在无关增量提交时反向覆盖另一实例写入的更新宽限截止时间（R8 P0-7）。
            if record.provenByCurrentEntitlements || graceObserved != nil || graceEnd != nil {
                var merged = PurchaseCache.GraceDeadlineRecord(
                    graceObservedAt: graceObserved,
                    gracePeriodExpirationDate: graceEnd,
                    verifiedSignedDate: graceVerifiedSigned
                )
                if let recID = record.id, let known = knownGraceDeadlines[recID] {
                    merged = PurchaseCache.mergeGraceDeadline(existing: merged, incoming: known)
                }
                let tmpKey = PurchaseCache.PersistedSourceVersion(
                    productID: record.productID,
                    ownershipKind: record.key.ownershipKind,
                    chainID: record.key.chainID,
                    id: record.id,
                    purchaseDate: record.purchaseDate
                ).storageKey
                if let existing = versions[tmpKey], existing.id == record.id {
                    merged = PurchaseCache.mergeGraceDeadline(
                        existing: merged,
                        incoming: PurchaseCache.GraceDeadlineRecord(
                            graceObservedAt: existing.graceObservedAt,
                            gracePeriodExpirationDate: existing.gracePeriodExpirationDate,
                            verifiedSignedDate: existing.graceVerifiedSignedDate
                        )
                    )
                }
                graceObserved = merged.graceObservedAt
                graceEnd = merged.gracePeriodExpirationDate
                graceVerifiedSigned = merged.verifiedSignedDate
            }
            let entry = PurchaseCache.PersistedSourceVersion(
                productID: record.productID,
                ownershipKind: record.key.ownershipKind,
                chainID: record.key.chainID,
                id: record.id,
                purchaseDate: record.purchaseDate,
                expirationDate: record.expirationDate,
                signedDate: record.signedDate,
                graceObservedAt: graceObserved,
                gracePeriodExpirationDate: graceEnd,
                graceVerifiedSignedDate: graceVerifiedSigned,
                lastVerifiedAt: record.lastVerifiedAt
            )
            // 增量持久化合并时，若共享缓存已有同来源的严格更新版本，不得被旧内存记录反向覆盖（R7 P1-1）。
            if !complete,
               let existing = versions[entry.storageKey],
               Self.isVersionStrictlyOlder(
                   (entry.id, entry.purchaseDate, entry.expirationDate, entry.signedDate),
                   than: (existing.id, existing.purchaseDate, existing.expirationDate, existing.signedDate)
               ) {
                continue
            }
            versions[entry.storageKey] = entry
        }
        persistedSourceVersions = versions
        durability.setActiveSourceVersions(versions)
        return versions
    }

    private func hasRemainingPersistedSource(
        for productID: String,
        excluding revokedSourceKey: EntitlementSourceKey,
        excludingID: UInt64?,
        excludingKeys: Set<String>,
        now: Date
    ) -> Bool {
        for (storageKey, entry) in persistedSourceVersions {
            guard entry.productID == productID else { continue }
            if excludingKeys.contains(storageKey) { continue }
            if let id = entry.id, revokedTransactionIDs.contains(id) { continue }
            if let excludingID, let entryID = entry.id, entryID == excludingID { continue }
            if entry.ownershipKind == revokedSourceKey.ownershipKind {
                if revokedSourceKey.chainID == nil || entry.chainID == nil || entry.chainID == revokedSourceKey.chainID {
                    continue
                }
            }
            if isPersistedSourceGraceExpired(entry, now: now) { continue }
            return true
        }
        return false
    }

    private struct ApplyEntitlementsOutcome {
        let didMutate: Bool
        let appliedRevocation: Bool
    }

    @discardableResult
    private func applyEntitlements(
        _ items: [EntitlementTransaction], complete: Bool, currentSnapshot: Bool
    ) throws -> ApplyEntitlementsOutcome {
        let now = Date()
        let hadPreviousSubscription = entitlementHasActiveSubscription || !offlineCachedSubscriptionIDs.isEmpty

        // 多 manager 共享命名空间同步：合入最新撤销墓碑、完整快照纪元、命名空间版本、宽限截止时间、
        // 持久化来源与另一实例新提交的独立权益（R6 P0-1 / P0-2 / P1-5）。
        syncSharedNamespaceCacheState(now: now)
        let previouslyRevokedIDs = revokedTransactionIDs
        let priorLedger = durability.getEntitlementLedger()
        let priorActiveRecords = activeEntitlementRecords
        let priorPersistedSources = persistedSourceVersions
        let currentBaseEpoch = max(localSnapshotEpoch, durability.getSnapshotEpoch())
        let currentBaseVersion = max(localNamespaceVersion, durability.getNamespaceVersion())
        let targetEpoch: UInt64 = complete ? (currentBaseEpoch + 1) : currentBaseEpoch
        let targetNamespaceVersion: UInt64 = currentBaseVersion + 1

        var records: [EntitlementSourceKey: EntitlementRecord] = complete
            ? [:]
            : activeEntitlementRecords.filter { _, rec in
                if !catalog.allProductIDs.contains(rec.productID) { return false }
                if let id = rec.id, revokedTransactionIDs.contains(id) { return false }
                if isRecordExpired(rec, now: now) { return false }
                return true
            }

        var offlineSources = complete ? [] : offlineCachedSources
        var legacyOfflineSubs: Set<String> = complete ? [] : offlineCachedSubscriptionIDs.filter { productID in
            subscriptionProductIDSet.contains(productID)
                && !priorPersistedSources.values.contains(where: { $0.productID == productID })
        }
        var preservedLifetimeIDs: Set<String>
        if complete {
            preservedLifetimeIDs = []
        } else if isExplicitLifetimeDenied(
            ledger: priorLedger,
            hasNewerEpoch: false,
            latestPersistedPurchases: purchasedProductIDs
        ) {
            preservedLifetimeIDs = []
        } else {
            preservedLifetimeIDs = lifetimePurchases(from: purchasedProductIDs)
        }

        var revokedSubscription = false
        var removedAnySubscription = false
        var appliedRevocation = false
        var addedPositiveSubscription = false
        var forceValidationWriteFromPending = false
        var forceValidationClearFromPending = false
        var newlyAddedSubIDs: Set<String> = []
        var didMutate = complete
        var newlyRevokedIDs: Set<UInt64> = []
        var newlyRevokedMeta: [UInt64: PurchaseCache.RevokedTransactionMeta] = [:]
        var newlyUpgradedIDs: Set<UInt64> = []
        var reversedRevokedIDs: Set<UInt64> = []
        var newlyRecordedReversals: [UInt64: Date] = [:]
        var removedReversalIDs: Set<UInt64> = []
        var newlyRecordedChainWatermarks: [String: PurchaseCache.ChainNegativeWatermark] = [:]
        var removedChainWatermarkKeys: Set<String> = []
        var removedPersistedSourceKeys: Set<String> = []
        var newlyObservedGraceDeadlines: [UInt64: PurchaseCache.GraceDeadlineRecord] = [:]
        var touchedItemIDs: Set<UInt64> = []
        var freshSnapshotZeroPriceIDs: Set<String> = []
        let revokedAnyInBatch = items.contains { supports($0) && $0.revocationDate != nil }

        var groupedByProduct: [String: [EntitlementTransaction]] = [:]
        for item in items where supports(item) {
            groupedByProduct[item.productID, default: []].append(item)
            if let id = item.id { touchedItemIDs.insert(id) }
        }

        for productID in groupedByProduct.keys.sorted() {
            let productItems = groupedByProduct[productID]!
            var batchRevokedIDs: Set<UInt64> = []
            var batchUpgradedIDs: Set<UInt64> = []
            for item in productItems {
                if let itemID = item.id {
                    if item.revocationDate != nil { batchRevokedIDs.insert(itemID) }
                    if item.isUpgraded { batchUpgradedIDs.insert(itemID) }
                }
            }

            let sortedItems = productItems.sorted {
                Self.batchSortKey(for: $0, currentSnapshot: currentSnapshot, now: now)
                    < Self.batchSortKey(for: $1, currentSnapshot: currentSnapshot, now: now)
            }

            for item in sortedItems {
                let sourceKey = EntitlementSourceKey(
                    productID: productID,
                    originalID: item.originalID,
                    ownershipType: item.ownershipType
                )
                let versionStorageKey = PurchaseCache.PersistedSourceVersion(
                    productID: productID,
                    ownershipKind: sourceKey.ownershipKind,
                    chainID: sourceKey.chainID,
                    id: item.id,
                    purchaseDate: item.purchaseDate
                ).storageKey
                let isExpired = item.expirationDate.map { $0 <= now } ?? false

                // 精确同来源匹配优先；仅在负交易（如迟到旧链退款）或缺失 originalID 时跨 chainID 按同 ownershipKind 对比（R5 P1-1）。
                let exactOrSameChainRecord: EntitlementRecord?
                if let exact = records[sourceKey] {
                    exactOrSameChainRecord = exact
                } else {
                    let sameChainCandidates = records.values.filter { rec in
                        guard rec.productID == productID else { return false }
                        if let itemID = item.id, let recID = rec.id, itemID == recID { return true }
                        guard rec.key.ownershipKind == sourceKey.ownershipKind else { return false }
                        if let io = item.originalID, let ro = rec.originalID {
                            return io == ro
                        }
                        return true
                    }
                    exactOrSameChainRecord = sameChainCandidates.max { Self.recordPrecedes($0, $1) }
                }

                // 同时支持内存宽限重投与冷启动持久化宽限重投（R6 P1-4 反例 A）。
                let isPersistedColdGraceRedelivery: Bool = {
                    guard !currentSnapshot,
                          !complete,
                          item.revocationDate == nil,
                          !item.isUpgraded,
                          isExpired,
                          exactOrSameChainRecord == nil,
                          let itemID = item.id,
                          !revokedTransactionIDs.contains(itemID) else { return false }
                    let persisted = priorPersistedSources[versionStorageKey]
                    let matchesPersisted = persisted?.id == itemID
                        && (persisted?.graceObservedAt != nil || persisted?.gracePeriodExpirationDate != nil)
                    let known = knownGraceDeadlines[itemID]
                    guard matchesPersisted || (persisted?.id == itemID && known != nil) else { return false }
                    let merged = resolvedGraceDeadline(
                        graceObservedAt: persisted?.graceObservedAt,
                        gracePeriodExpirationDate: persisted?.gracePeriodExpirationDate,
                        graceVerifiedSignedDate: persisted?.graceVerifiedSignedDate,
                        transactionID: itemID
                    )
                    return !isGraceDeadlineExpired(
                        graceObservedAt: merged.graceObservedAt,
                        gracePeriodExpirationDate: merged.gracePeriodExpirationDate,
                        now: now
                    )
                }()

                let isGraceRedelivery = (!currentSnapshot
                    && item.revocationDate == nil
                    && !item.isUpgraded
                    && isExpired
                    && exactOrSameChainRecord?.provenByCurrentEntitlements == true
                    && (item.id != nil && item.id == exactOrSameChainRecord?.id))
                    || isPersistedColdGraceRedelivery

                let isNegative = !isGraceRedelivery && Self.isNegativeEntitlement(item, currentSnapshot: currentSnapshot, now: now)

                let matchingRecord: EntitlementRecord?
                if let exactOrSameChainRecord {
                    matchingRecord = exactOrSameChainRecord
                } else if isNegative && item.originalID == nil {
                    // 仅对缺失链标识（originalID == nil）的兼容负交易按 ownershipKind 兜底匹配，
                    // 有明确 originalID 时严禁跨独立交易链比较（R7 P0-3）。
                    let sameOwnershipRecords = records.values.filter { rec in
                        rec.productID == productID && rec.key.ownershipKind == sourceKey.ownershipKind
                    }
                    matchingRecord = sameOwnershipRecords.max { Self.recordPrecedes($0, $1) }
                } else {
                    matchingRecord = nil
                }

                // 1) 同 ID 批次或历史撤销/升级墓碑防护 + 交易链负版本水位线防护（R8 P0-2 / P1-1 / P0-02）。
                if !isNegative {
                    if let itemID = item.id {
                        if batchRevokedIDs.contains(itemID) || batchUpgradedIDs.contains(itemID) {
                            continue
                        }
                        if upgradedTransactionIDs.contains(itemID) {
                            continue
                        }
                        if revokedTransactionIDs.contains(itemID) {
                            let blockedByNewer = matchingRecord.map {
                                Self.isStrictlyOlder(item, than: ($0.id, $0.purchaseDate, $0.expirationDate, $0.signedDate))
                            } ?? false
                            let newerThanRevocation: Bool
                            if let itemSigned = item.signedDate,
                               let revokedSigned = revokedTransactionMeta[itemID]?.signedDate {
                                newerThanRevocation = itemSigned.timeIntervalSince1970 > revokedSigned.timeIntervalSince1970 + Self.dateOrderingEpsilon
                            } else {
                                newerThanRevocation = false
                            }
                            if currentSnapshot && complete && item.revocationDate == nil && !blockedByNewer && newerThanRevocation,
                               let itemSigned = item.signedDate {
                                revokedTransactionIDs.remove(itemID)
                                revokedTransactionMeta.removeValue(forKey: itemID)
                                reversedRevokedIDs.insert(itemID)
                                revokedReversals[itemID] = itemSigned
                                newlyRecordedReversals[itemID] = itemSigned
                                if let wm = chainNegativeWatermarks[versionStorageKey], wm.id == itemID, wm.isRevocation {
                                    chainNegativeWatermarks.removeValue(forKey: versionStorageKey)
                                    removedChainWatermarkKeys.insert(versionStorageKey)
                                }
                            } else {
                                continue
                            }
                        }
                    }

                    // 校验交易链负版本水位线：同链已确认更新退款/升级/过期后，严格更旧的正交易（即使不同 ID）
                    // 以及跨重启同 ID 同版本的已升级正交易绝不得重放复活（R9 P0-3 / R8 P0-2）。
                    let blockedByChainWatermark: Bool = {
                        let matchesWatermarkBlock: (PurchaseCache.ChainNegativeWatermark) -> Bool = { wm in
                            if Self.isStrictlyOlder(item, than: (wm.id, wm.purchaseDate, wm.expirationDate, wm.signedDate)) {
                                return true
                            }
                            if wm.isUpgraded,
                               let itemID = item.id,
                               let wmID = wm.id,
                               itemID == wmID {
                                let wmIsStrictlyOlder = Self.isVersionStrictlyOlder(
                                    (wm.id, wm.purchaseDate, wm.expirationDate, wm.signedDate),
                                    than: (item.id, item.purchaseDate, item.expirationDate, item.signedDate)
                                )
                                return !wmIsStrictlyOlder
                            }
                            return false
                        }
                        if let wm = chainNegativeWatermarks[versionStorageKey] {
                            return matchesWatermarkBlock(wm)
                        }
                        if item.originalID == nil {
                            return chainNegativeWatermarks.values.contains { wm in
                                wm.productID == productID
                                    && wm.ownershipKind == sourceKey.ownershipKind
                                    && matchesWatermarkBlock(wm)
                            }
                        }
                        return false
                    }()
                    if blockedByChainWatermark {
                        continue
                    }
                }

                // 2) 比对同来源当前活跃记录或冷启动持久化来源完整版本（含 expirationDate / signedDate）：
                // 存在明确 originalID 时正负交易使用同一来源链匹配条件，防止独立交易链阻断真实退款（R7 P0-3）。
                let matchingPersistedSources = persistedSourceVersions.values.filter { src in
                    guard src.productID == productID, src.ownershipKind == sourceKey.ownershipKind else { return false }
                    if let io = item.originalID, let sc = src.chainID, io != sc {
                        return false
                    }
                    return true
                }
                // 同 ID 的 isUpgraded=true 不可逆，无论 signedDate 新旧均须淘汰当前活跃/持久化记录（与批次交付保持一致，R11 P0-2A）。
                let isSameIDUpgradeActive = item.isUpgraded && item.id != nil && matchingRecord?.id == item.id
                let olderThanActive = isSameIDUpgradeActive ? false : (matchingRecord.map {
                    Self.isStrictlyOlder(item, than: ($0.id, $0.purchaseDate, $0.expirationDate, $0.signedDate))
                } ?? false)
                let olderThanPersisted: Bool
                if !complete && matchingRecord == nil {
                    olderThanPersisted = matchingPersistedSources.contains { src in
                        if item.isUpgraded && item.id != nil && src.id == item.id { return false }
                        return Self.isStrictlyOlder(item, than: (src.id, src.purchaseDate, src.expirationDate, src.signedDate))
                    }
                } else {
                    olderThanPersisted = false
                }
                let isDifferentAlreadyRevokedPersisted: Bool
                if !complete && isNegative && item.revocationDate != nil,
                   let itemID = item.id,
                   revokedTransactionIDs.contains(itemID) {
                    isDifferentAlreadyRevokedPersisted = matchingPersistedSources.contains { src in
                        guard let activeID = src.id else { return false }
                        return itemID != activeID && !revokedTransactionIDs.contains(activeID)
                    }
                } else {
                    isDifferentAlreadyRevokedPersisted = false
                }

                let hasSupersededOnlyOtherChain: Bool = {
                    guard isNegative,
                          matchingRecord == nil,
                          matchingPersistedSources.isEmpty,
                          (item.id.map { (pendingPersistenceByID[$0] ?? []).isEmpty } ?? true) else {
                        return false
                    }
                    // 本交易链当前既无活跃记录也无持久化来源；若同商品同所有权下已有严格更新的其他活跃/持久化来源
                    // （例如已被新订阅链替代的古代旧链迟到过期/升级/退款），仅持久化墓碑但不干扰新订阅、不误发退款通知；
                    // 若本链本身在内存中或持久化来源中仍活跃（R7 P0-3），matchingRecord/matchingPersistedSources 非空，绝不进入此分支。
                    let newerActiveOtherChain = records.values.contains { rec in
                        rec.productID == productID
                            && rec.key.ownershipKind == sourceKey.ownershipKind
                            && Self.isStrictlyOlder(item, than: (rec.id, rec.purchaseDate, rec.expirationDate, rec.signedDate))
                    }
                    let newerPersistedOtherChain = !complete && persistedSourceVersions.values.contains { src in
                        src.productID == productID
                            && src.ownershipKind == sourceKey.ownershipKind
                            && Self.isStrictlyOlder(item, than: (src.id, src.purchaseDate, src.expirationDate, src.signedDate))
                    }
                    return newerActiveOtherChain || newerPersistedOtherChain
                }()

                if olderThanActive || olderThanPersisted || isDifferentAlreadyRevokedPersisted || hasSupersededOnlyOtherChain {
                    if item.isUpgraded, let itemID = item.id {
                        upgradedTransactionIDs.insert(itemID)
                        // 独立持久化并回读已升级交易 ID，避免后续同链其他交易的退款解除抹除历史升级事实（R11 P0-2B）。
                        durability.recordUpgradedTransactionIDs([itemID])
                        guard durability.getRawUpgradedTransactionIDs().contains(itemID) else {
                            pendingPersistenceByID[itemID, default: []].insert(.watermarks)
                            throw PersistenceError.writeFailed
                        }
                    }
                    // 区分同 ID 过时撤销（已被更新完整正快照 S2 逆转的旧退款 S1）与不同 ID 历史撤销：
                    // 同 ID 过时撤销（含跨实例已记录解除签名时间）绝不得重新插入墓碑或写入负水位线杀死当前有效 S2（R7 P1-2 / R8 P1-1）；
                    // 其余所有历史负交易（含同链历史升级/退款与独立链历史负交易）统一持久化并精确回读墓碑与链负水位线（R10 P0-2 / R9 P0-3）。
                    let isSupersededSameID: Bool = {
                        guard item.revocationDate != nil, let itemID = item.id else { return false }
                        return (matchingRecord?.id == itemID)
                            || matchingPersistedSources.contains(where: { $0.id == itemID })
                            || (revokedReversals[itemID].map { revDate in
                                let itemSig = item.signedDate ?? item.revocationDate
                                return itemSig == nil || itemSig!.timeIntervalSince1970 <= revDate.timeIntervalSince1970 + Self.dateOrderingEpsilon
                            } ?? false)
                    }()
                    if item.revocationDate != nil, let itemID = item.id, !isSupersededSameID {
                        let meta = PurchaseCache.RevokedTransactionMeta(
                            productID: productID,
                            signedDate: item.signedDate ?? item.revocationDate ?? now
                        )
                        revokedTransactionIDs.insert(itemID)
                        revokedTransactionMeta[itemID] = meta
                        durability.recordRevokedTransactionMeta([itemID: meta])
                        durability.recordRevokedTransactionIDs([itemID])
                        guard durability.getRawRevokedTransactionIDs().contains(itemID),
                              Self.revokedMetaSatisfies(stored: durability.getRawRevokedTransactionMeta()[itemID], expected: meta) else {
                            pendingPersistenceByID[itemID, default: []].insert(.tombstones)
                            throw PersistenceError.writeFailed
                        }
                        if var pending = pendingPersistenceByID[itemID] {
                            pending.remove(.tombstones)
                            if pending.isEmpty { pendingPersistenceByID.removeValue(forKey: itemID) }
                            else { pendingPersistenceByID[itemID] = pending }
                        }
                    }
                    if isNegative && !isSupersededSameID {
                        let negKind: PurchaseCache.ChainNegativeWatermark.NegativeKind = item.revocationDate != nil
                            ? .revoked
                            : (item.isUpgraded ? .upgraded : .expired)
                        let historicalWM = PurchaseCache.ChainNegativeWatermark(
                            productID: productID,
                            ownershipKind: sourceKey.ownershipKind,
                            chainID: sourceKey.chainID,
                            id: item.id,
                            purchaseDate: item.purchaseDate,
                            expirationDate: item.expirationDate,
                            signedDate: item.signedDate ?? item.revocationDate,
                            kind: negKind
                        )
                        let mergedHistoricalWM = PurchaseCache.newerChainNegativeWatermark(
                            existing: chainNegativeWatermarks[versionStorageKey],
                            incoming: historicalWM
                        )
                        chainNegativeWatermarks[versionStorageKey] = mergedHistoricalWM
                        durability.recordChainNegativeWatermarks([versionStorageKey: mergedHistoricalWM])
                        guard Self.chainWatermarkSatisfies(
                            stored: durability.getRawChainNegativeWatermarks()[versionStorageKey],
                            expected: mergedHistoricalWM
                        ) else {
                            if let itemID = item.id {
                                pendingPersistenceByID[itemID, default: []].insert(.watermarks)
                            }
                            throw PersistenceError.writeFailed
                        }
                        if let itemID = item.id, var pending = pendingPersistenceByID[itemID] {
                            pending.remove(.watermarks)
                            if pending.isEmpty { pendingPersistenceByID.removeValue(forKey: itemID) }
                            else { pendingPersistenceByID[itemID] = pending }
                        }
                    }
                    continue
                }

                if isNegative {
                    let pendingForNegative = item.id.flatMap { pendingPersistenceByID[$0] } ?? []
                    let hasPendingForNegativeItem = !pendingForNegative.isEmpty
                    if pendingForNegative.contains(.validationTimeClear) {
                        forceValidationClearFromPending = true
                    }

                    // 若该同 ID 退款严格不晚于已确认解除签名时间（例如 S2 过期后迟到重投旧退款 S1），绝不重新插入墓碑（R8 P1-1）。
                    if item.revocationDate != nil,
                       let itemID = item.id,
                       let reversedDate = revokedReversals[itemID] {
                        let itemSig = item.signedDate ?? item.revocationDate
                        if itemSig == nil || itemSig!.timeIntervalSince1970 <= reversedDate.timeIntervalSince1970 + Self.dateOrderingEpsilon {
                            continue
                        } else {
                            revokedReversals.removeValue(forKey: itemID)
                            removedReversalIDs.insert(itemID)
                        }
                    }

                    var isNewRevocation = false
                    var needsTombstoneOnDisk = false
                    var needsUpgradedIDOnDisk = false
                    if let itemID = item.id {
                        if item.revocationDate != nil {
                            if !previouslyRevokedIDs.contains(itemID)
                                || (hasPendingForNegativeItem && !notifiedRefundedTransactionIDs.contains(itemID)) {
                                isNewRevocation = true
                            }
                            let meta = PurchaseCache.RevokedTransactionMeta(
                                productID: productID,
                                signedDate: item.signedDate ?? item.revocationDate ?? now
                            )
                            revokedTransactionIDs.insert(itemID)
                            revokedTransactionMeta[itemID] = meta
                            if !durability.getRawRevokedTransactionIDs().contains(itemID)
                                || !Self.revokedMetaSatisfies(stored: durability.getRawRevokedTransactionMeta()[itemID], expected: meta) {
                                needsTombstoneOnDisk = true
                            }
                            if isNewRevocation || needsTombstoneOnDisk || pendingForNegative.contains(.tombstones) {
                                newlyRevokedIDs.insert(itemID)
                                newlyRevokedMeta[itemID] = meta
                            }
                        }
                        if item.isUpgraded {
                            upgradedTransactionIDs.insert(itemID)
                            if !durability.getRawUpgradedTransactionIDs().contains(itemID) {
                                needsUpgradedIDOnDisk = true
                                newlyUpgradedIDs.insert(itemID)
                            }
                        }
                    }

                    // 为该交易链记录最新负版本水位线（区分过期 / 升级 / 退款），并核验原始水位线键是否落盘（R9 P0-3 / P0-6）。
                    let negKind: PurchaseCache.ChainNegativeWatermark.NegativeKind = item.revocationDate != nil
                        ? .revoked
                        : (item.isUpgraded ? .upgraded : .expired)
                    let incomingWatermark = PurchaseCache.ChainNegativeWatermark(
                        productID: productID,
                        ownershipKind: sourceKey.ownershipKind,
                        chainID: sourceKey.chainID,
                        id: item.id,
                        purchaseDate: item.purchaseDate,
                        expirationDate: item.expirationDate,
                        signedDate: item.signedDate ?? item.revocationDate,
                        kind: negKind
                    )
                    let mergedWatermark = PurchaseCache.newerChainNegativeWatermark(
                        existing: chainNegativeWatermarks[versionStorageKey],
                        incoming: incomingWatermark
                    )
                    let rawWatermarkSatisfied = Self.chainWatermarkSatisfies(
                        stored: durability.getRawChainNegativeWatermarks()[versionStorageKey],
                        expected: mergedWatermark
                    )
                    if chainNegativeWatermarks[versionStorageKey] != mergedWatermark || !rawWatermarkSatisfied {
                        chainNegativeWatermarks[versionStorageKey] = mergedWatermark
                        newlyRecordedChainWatermarks[versionStorageKey] = mergedWatermark
                    }

                    let hadExistingProduct = matchingRecord != nil
                        || purchasedProductIDs.contains(productID)
                        || legacyOfflineSubs.contains(productID)
                        || offlineSources.contains(where: { priorPersistedSources[$0]?.productID == productID })
                        || preservedLifetimeIDs.contains(productID)

                    if item.id == nil && item.revocationDate != nil && hadExistingProduct {
                        isNewRevocation = true
                    }

                    var removedRecordForItem = false
                    if records.removeValue(forKey: sourceKey) != nil {
                        removedRecordForItem = true
                    } else {
                        let matchingKeys = records.compactMap { k, rec -> EntitlementSourceKey? in
                            guard rec.productID == productID else { return nil }
                            if let itemID = item.id, let recID = rec.id, itemID == recID {
                                return k
                            }
                            guard rec.key.ownershipKind == sourceKey.ownershipKind else { return nil }
                            if let orig = item.originalID, let recOrig = rec.originalID, orig != recOrig {
                                return nil
                            }
                            return Self.isStrictlyOlder(item, than: (rec.id, rec.purchaseDate, rec.expirationDate, rec.signedDate)) ? nil : k
                        }
                        for k in matchingKeys {
                            records.removeValue(forKey: k)
                            removedRecordForItem = true
                        }
                    }

                    // 统一负交易的来源匹配规则：同商品、同所有权且同交易链（或同 ID）下，
                    // 更新版本的负状态淘汰不晚于它的旧持久化/离线来源，同时保留其他独立 originalID（R6 P0-4 / R5 P1-1）。
                    for (storageKey, entry) in persistedSourceVersions where entry.productID == productID {
                        let sameID = (item.id != nil && entry.id == item.id)
                        let sameChain = (entry.ownershipKind == sourceKey.ownershipKind)
                            && (sourceKey.chainID == nil || entry.chainID == nil || entry.chainID == sourceKey.chainID)
                        guard sameID || sameChain else { continue }
                        if !Self.isStrictlyOlder(item, than: (entry.id, entry.purchaseDate, entry.expirationDate, entry.signedDate)) {
                            removedPersistedSourceKeys.insert(storageKey)
                            offlineSources.remove(storageKey)
                        }
                    }

                    let stillHasProduct = records.values.contains { $0.productID == productID }
                        || (!complete && hasRemainingPersistedSource(
                            for: productID,
                            excluding: sourceKey,
                            excludingID: item.id,
                            excludingKeys: removedPersistedSourceKeys,
                            now: now
                        ))
                    if !stillHasProduct {
                        legacyOfflineSubs.remove(productID)
                        if item.productType == .nonConsumable {
                            preservedLifetimeIDs.remove(productID)
                        }
                    }
                    if isNewRevocation {
                        appliedRevocation = true
                    }
                    if item.productType == .autoRenewable && (removedRecordForItem || !removedPersistedSourceKeys.isEmpty || !stillHasProduct) {
                        removedAnySubscription = true
                    }
                    if item.productType == .autoRenewable && !stillHasProduct {
                        revokedSubscription = revokedSubscription || item.revocationDate != nil
                    }
                    // 重建后即使内存待办为空，也要检查磁盘实际状态：无任何剩余有效订阅却残留 lastValidationTime 时强制进入清除重试（R9 P1-2）。
                    let noRemainingAnySubscription = records.values.filter({ $0.productType == .autoRenewable && !isRecordExpired($0, now: now) }).isEmpty
                        && offlineSources.isEmpty
                        && legacyOfflineSubs.isEmpty
                    let needsValidationClearOnDisk = item.productType == .autoRenewable
                        && !stillHasProduct
                        && noRemainingAnySubscription
                        && purchaseCache.getLastValidationTime() != nil
                    if needsValidationClearOnDisk {
                        forceValidationClearFromPending = true
                    }
                    // 同时核验原始来源分键与账本来源分键中是否仍残留匹配该负交易的未清除来源（防止重建后绕过半删除，R11 P1-1）。
                    var hasStaleSourceOnDiskForNegative = false
                    let rawSourcesForNeg = durability.getRawActiveSourceVersions()
                    let ledgerSourcesForNeg = priorLedger?.sources ?? [:]
                    let allDiskSourceKeys = Set(rawSourcesForNeg.keys).union(ledgerSourcesForNeg.keys)
                    for storageKey in allDiskSourceKeys {
                        let candidateEntries = [rawSourcesForNeg[storageKey], ledgerSourcesForNeg[storageKey]].compactMap { $0 }
                        for entry in candidateEntries where entry.productID == productID {
                            let sameID = (item.id != nil && entry.id == item.id)
                            let sameChain = (entry.ownershipKind == sourceKey.ownershipKind)
                                && (sourceKey.chainID == nil || entry.chainID == nil || entry.chainID == sourceKey.chainID)
                            guard sameID || sameChain else { continue }
                            if sameID && item.isUpgraded {
                                removedPersistedSourceKeys.insert(storageKey)
                                offlineSources.remove(storageKey)
                                hasStaleSourceOnDiskForNegative = true
                            } else if !Self.isStrictlyOlder(item, than: (entry.id, entry.purchaseDate, entry.expirationDate, entry.signedDate)) {
                                removedPersistedSourceKeys.insert(storageKey)
                                offlineSources.remove(storageKey)
                                hasStaleSourceOnDiskForNegative = true
                            }
                        }
                    }

                    // 若该负交易存在未满足的待持久化义务、磁盘缺失水位线/墓碑/升级 ID、残留未删来源或残留验证时间，严禁提前返回并 finish（R11 P1-1 / R9 P0-6 / P1-2）。
                    if hadExistingProduct
                        || !newlyRevokedIDs.isEmpty
                        || isNewRevocation
                        || !removedPersistedSourceKeys.isEmpty
                        || !newlyRecordedChainWatermarks.isEmpty
                        || !newlyUpgradedIDs.isEmpty
                        || hasPendingForNegativeItem
                        || needsTombstoneOnDisk
                        || needsUpgradedIDOnDisk
                        || hasStaleSourceOnDiskForNegative
                        || needsValidationClearOnDisk {
                        didMutate = true
                    }
                    continue
                }

                // 账单宽限仅在权威 currentSnapshot 返回已过期交易或已确认宽限重投时为真（test11 / test15 / R6 P1-4）。
                let provenGrace = (currentSnapshot && isExpired) || isGraceRedelivery

                // 从内存既有记录、持久化来源与 knownGraceDeadlines 恢复既有宽限首次观察时间、截止时间与续订签名版本：
                // 严禁把交易自身 signedDate 混充为续订信息签名版本 verifiedSignedDate（R8 P0-7）。
                let priorGraceObservedAt: Date?
                let priorGracePeriodEnd: Date?
                let priorGraceVerifiedSignedDate: Date?
                if provenGrace {
                    var mergedDeadline: PurchaseCache.GraceDeadlineRecord? = nil
                    if let itemID = item.id, let known = knownGraceDeadlines[itemID] {
                        mergedDeadline = PurchaseCache.mergeGraceDeadline(existing: mergedDeadline, incoming: known)
                    }
                    if let m = matchingRecord, m.id == item.id {
                        mergedDeadline = PurchaseCache.mergeGraceDeadline(
                            existing: mergedDeadline,
                            incoming: .init(
                                graceObservedAt: m.graceObservedAt,
                                gracePeriodExpirationDate: m.gracePeriodExpirationDate,
                                verifiedSignedDate: m.graceVerifiedSignedDate
                            )
                        )
                    }
                    if let priorRec = priorActiveRecords[sourceKey], priorRec.id == item.id {
                        mergedDeadline = PurchaseCache.mergeGraceDeadline(
                            existing: mergedDeadline,
                            incoming: .init(
                                graceObservedAt: priorRec.graceObservedAt,
                                gracePeriodExpirationDate: priorRec.gracePeriodExpirationDate,
                                verifiedSignedDate: priorRec.graceVerifiedSignedDate
                            )
                        )
                    }
                    if let persisted = priorPersistedSources[versionStorageKey], persisted.id == item.id {
                        mergedDeadline = PurchaseCache.mergeGraceDeadline(
                            existing: mergedDeadline,
                            incoming: .init(
                                graceObservedAt: persisted.graceObservedAt,
                                gracePeriodExpirationDate: persisted.gracePeriodExpirationDate,
                                verifiedSignedDate: persisted.graceVerifiedSignedDate
                            )
                        )
                    }
                    priorGraceObservedAt = mergedDeadline?.graceObservedAt ?? now
                    priorGracePeriodEnd = mergedDeadline?.gracePeriodExpirationDate
                    priorGraceVerifiedSignedDate = mergedDeadline?.verifiedSignedDate
                    // 若该交易已存在明确终结/过期的宽限截止时间（例如此前已收到无宽限 .inBillingRetryPeriod 或 .expired），
                    // 部分扫描绝不得将其重新建立为有效推断宽限（R11 P0-1B）。
                    if isGraceDeadlineExpired(
                        graceObservedAt: priorGraceObservedAt,
                        gracePeriodExpirationDate: priorGracePeriodEnd,
                        now: now
                    ) {
                        continue
                    }
                    if let itemID = item.id {
                        let deadline = PurchaseCache.GraceDeadlineRecord(
                            graceObservedAt: priorGraceObservedAt,
                            gracePeriodExpirationDate: priorGracePeriodEnd,
                            verifiedSignedDate: priorGraceVerifiedSignedDate
                        )
                        knownGraceDeadlines[itemID] = deadline
                        newlyObservedGraceDeadlines[itemID] = deadline
                    }
                } else {
                    priorGraceObservedAt = nil
                    priorGracePeriodEnd = nil
                    priorGraceVerifiedSignedDate = nil
                }

                let persistedEntryForItem = priorPersistedSources[versionStorageKey]
                let expectedSourceVerifiedAt: Date? = {
                    guard item.productType == .autoRenewable else { return nil }
                    // 仅完整快照或直接交易交付（非部分扫描）可建立该来源自身的确认验证时间（R11 P1-4）。
                    if complete || !currentSnapshot {
                        return persistedEntryForItem?.lastVerifiedAt
                    }
                    return persistedEntryForItem?.lastVerifiedAt
                }()

                let expectedVersionEntry = PurchaseCache.PersistedSourceVersion(
                    productID: productID,
                    ownershipKind: sourceKey.ownershipKind,
                    chainID: sourceKey.chainID,
                    id: item.id,
                    purchaseDate: item.purchaseDate,
                    expirationDate: item.expirationDate,
                    signedDate: item.signedDate,
                    graceObservedAt: priorGraceObservedAt,
                    gracePeriodExpirationDate: priorGracePeriodEnd,
                    graceVerifiedSignedDate: priorGraceVerifiedSignedDate,
                    lastVerifiedAt: expectedSourceVerifiedAt
                )

                // 按交易维度检查是否存在未满足的持久化义务：中间插入其他无关成功交付不得解除本交易的待重试标记（R6 P1-1 / R8 P1-2）。
                let pendingForItem = item.id.flatMap { pendingPersistenceByID[$0] } ?? []
                if pendingForItem.contains(.validationTimeWrite) {
                    forceValidationWriteFromPending = true
                }
                if pendingForItem.contains(.validationTimeClear) {
                    forceValidationClearFromPending = true
                }
                let reversalOnDiskOK: Bool = {
                    guard let itemID = item.id, let expectedRev = revokedReversals[itemID] else { return true }
                    guard let rawRev = durability.getRawRevokedReversals()[itemID] else { return false }
                    return rawRev.timeIntervalSince1970 >= expectedRev.timeIntervalSince1970 - Self.dateOrderingEpsilon
                }()
                let confirmedSubValidationTimeOK: Bool = {
                    // 订阅交付幂等判定必须确认当前离线保护窗口仍有效（未过期的全局验证时间或该来源自身的有效验证时间），
                    // 避免既有过期的非空验证时间 T0 让直接交付跳过验证时间刷新（R11 P1-4A / R10 P1-6）。
                    let globalOK = globalOfflineProtectionStatus(ledger: priorLedger, now: now).isProtected
                    let sourceOwnOK: Bool = {
                        guard let stored = persistedEntryForItem else { return false }
                        return sourceOwnOfflineProtection(storageKey: versionStorageKey, entry: stored, now: now).isProtected
                    }()
                    if let priorLedger {
                        let hasConfirmedGlobal = priorLedger.lastSubscriptionValidationTime != nil
                            && (!durability.isConcretePurchaseCache || purchaseCache.getLastValidationTime() != nil)
                            && globalOK
                        return hasConfirmedGlobal || sourceOwnOK
                    }
                    return (!durability.isConcretePurchaseCache || globalOK) || sourceOwnOK
                }()
                let alreadyPersistedInCache: Bool
                if !pendingForItem.isEmpty || !reversalOnDiskOK {
                    alreadyPersistedInCache = false
                } else if durability.isConcretePurchaseCache {
                    let hasIDInCache = purchaseCache.getLastValidPurchases().contains(productID)
                    let versionOK = Self.persistedSourceVersionMatches(
                        durability.getActiveSourceVersions()[expectedVersionEntry.storageKey],
                        expected: expectedVersionEntry
                    )
                    if item.productType == .nonConsumable {
                        alreadyPersistedInCache = hasIDInCache && purchaseCache.hasLifetimeEntitlement() && versionOK
                    } else {
                        alreadyPersistedInCache = hasIDInCache
                            && purchaseCache.getSubscriptionHistory().contains(productID)
                            && confirmedSubValidationTimeOK
                            && versionOK
                    }
                } else {
                    let versionOK = Self.persistedSourceVersionMatches(
                        durability.getActiveSourceVersions()[expectedVersionEntry.storageKey],
                        expected: expectedVersionEntry
                    )
                    if item.productType == .nonConsumable {
                        alreadyPersistedInCache = purchaseCache.getLastValidPurchases().contains(productID)
                            && (purchaseCache.hasLifetimeEntitlement() || (priorLedger?.hasLifetime == true))
                            && versionOK
                    } else {
                        alreadyPersistedInCache = purchaseCache.getLastValidPurchases().contains(productID)
                            && confirmedSubValidationTimeOK
                            && versionOK
                    }
                }

                let isZeroPriceLifetime = item.productType == .nonConsumable && !isExpired && item.price == .zero
                if isZeroPriceLifetime {
                    freshSnapshotZeroPriceIDs.insert(productID)
                }

                if !complete,
                   alreadyPersistedInCache,
                   let existing = records[sourceKey],
                   existing.isPersistedInSharedStore,
                   existing.id == item.id,
                   existing.originalID == item.originalID,
                   Self.datesEqual(existing.purchaseDate, item.purchaseDate),
                   Self.datesEqual(existing.expirationDate, item.expirationDate),
                   Self.datesEqual(existing.signedDate, item.signedDate),
                   existing.isTrial == item.isTrial,
                   existing.isZeroPriceLifetime == isZeroPriceLifetime,
                   existing.ownershipType == item.ownershipType,
                   existing.provenByCurrentEntitlements == provenGrace,
                   Self.datesEqual(existing.graceObservedAt, priorGraceObservedAt),
                   Self.datesEqual(existing.gracePeriodExpirationDate, priorGracePeriodEnd),
                   Self.datesEqual(existing.graceVerifiedSignedDate, priorGraceVerifiedSignedDate),
                   purchasedProductIDs.contains(productID) {
                    continue
                }

                didMutate = true
                // 完整快照重建已有相同已确认来源时保留其已提交事实，防止连续账本写失败后已确认来源退化为未确认并复活（R9 P0-4）。
                let previouslyConfirmedInSharedStore: Bool = {
                    if let prior = priorActiveRecords[sourceKey], prior.isPersistedInSharedStore, prior.id == item.id {
                        return true
                    }
                    if let persisted = priorPersistedSources[versionStorageKey], persisted.id == item.id {
                        return true
                    }
                    return false
                }()
                // 仅在存在其他待保护旧离线订阅、无法直接覆盖全局验证时间的直接订阅交付场景中，
                // 为本来源独立记录确认验证时间；其余情况统一由全局 5 步原子提交的 lastSubscriptionValidationTime 裁决，
                // 避免账本/版本键失败时绕过全局验证时间回滚（R11 P1-4 / R9 P0-7 / R8 P0-6）。
                let hasOtherOfflineSubsAtItem = !offlineSources.isEmpty || !legacyOfflineSubs.isEmpty
                let recordVerifiedAt: Date? = {
                    guard item.productType == .autoRenewable else { return nil }
                    if !currentSnapshot && !complete && hasOtherOfflineSubsAtItem {
                        return now
                    }
                    return priorActiveRecords[sourceKey]?.lastVerifiedAt ?? persistedEntryForItem?.lastVerifiedAt
                }()
                let newRecord = EntitlementRecord(
                    key: sourceKey,
                    productID: productID,
                    productType: item.productType,
                    id: item.id,
                    originalID: item.originalID,
                    purchaseDate: item.purchaseDate,
                    signedDate: item.signedDate,
                    expirationDate: item.expirationDate,
                    isTrial: item.isTrial,
                    isZeroPriceLifetime: isZeroPriceLifetime,
                    ownershipType: item.ownershipType,
                    provenByCurrentEntitlements: provenGrace,
                    graceObservedAt: priorGraceObservedAt,
                    gracePeriodExpirationDate: priorGracePeriodEnd,
                    graceVerifiedSignedDate: priorGraceVerifiedSignedDate,
                    observedAtSnapshotEpoch: currentBaseEpoch,
                    observedAtNamespaceVersion: currentBaseVersion,
                    isPersistedInSharedStore: previouslyConfirmedInSharedStore,
                    lastVerifiedAt: recordVerifiedAt,
                    transaction: (item.productType == .autoRenewable && isExpired && !provenGrace) ? nil : item.transaction
                )
                records[sourceKey] = newRecord
                if item.productType == .autoRenewable {
                    offlineSources.remove(versionStorageKey)
                    legacyOfflineSubs.remove(productID)
                    if !isRecordExpired(newRecord, now: now) {
                        addedPositiveSubscription = true
                        newlyAddedSubIDs.insert(productID)
                        purchaseCache.recordSubscriptionHistory([productID])
                    }
                } else if item.productType == .nonConsumable {
                    preservedLifetimeIDs.insert(productID)
                }
            }
        }

        // 在任何幂等/提前返回路径之前统一核验：
        // (1) 本批涉及交易是否存在未满足的内存待持久化义务（R10 P0-2）；
        // (2) 磁盘原始版本键是否滞后于已写账本（重建后仍必须补齐原始版本键，R10 P1-2）；
        // (3) 磁盘原始撤销解除键是否滞后于内存/账本状态（R10 P1-3）。
        if !didMutate && !touchedItemIDs.isEmpty {
            let hasPendingForTouched = !currentSnapshot && touchedItemIDs.contains { txID in
                !(pendingPersistenceByID[txID] ?? []).isEmpty
            }
            let hasVersionLagOnDisk = (priorLedger?.namespaceVersion ?? 0) > durability.getRawNamespaceVersion()
                || (priorLedger?.snapshotEpoch ?? 0) > durability.getRawSnapshotEpoch()
            let rawReversalsNow = durability.getRawRevokedReversals()
            let rawUpgradedNow = durability.getRawUpgradedTransactionIDs()
            let hasReversalLagOnDisk = touchedItemIDs.contains { txID in
                if let expectedDate = revokedReversals[txID] {
                    guard let storedDate = rawReversalsNow[txID] else { return true }
                    return storedDate.timeIntervalSince1970 < expectedDate.timeIntervalSince1970 - Self.dateOrderingEpsilon
                }
                return false
            }
            let hasUpgradedLagOnDisk = touchedItemIDs.contains { txID in
                upgradedTransactionIDs.contains(txID) && !rawUpgradedNow.contains(txID)
            }
            if hasPendingForTouched || hasVersionLagOnDisk || hasReversalLagOnDisk || hasUpgradedLagOnDisk {
                didMutate = true
            }
        }

        // 严格区分“仅忽略/幂等重复的交易”与“真实状态变更”（P1-04 / P1-06 / test29）。
        guard didMutate else {
            if currentSnapshot {
                zeroPriceLifetimeProductIDs = freshSnapshotZeroPriceIDs.intersection(
                    activeZeroPriceLifetimeProductIDs(from: records, now: now)
                )
            }
            if revokedAnyInBatch {
                hasVerifiedRevocation = true
            }
            return ApplyEntitlementsOutcome(didMutate: false, appliedRevocation: false)
        }

        entitlementRevision += 1
        if !currentSnapshot {
            retireActiveRefreshForSupersedingMutation()
        }

        // 统一补齐本批涉及交易在原始分键上缺失的撤销解除、水位线、升级 ID 与墓碑操作（含写入与删除双向修复，R11 P0-2 / R10 P1-3 / P0-2）；
        // 仅针对本批 touchedItemIDs 执行强约束补写，避免他方交易的未完成故障阻塞无关新交易的正常交付。
        let repairIDs = touchedItemIDs
        if !repairIDs.isEmpty {
            let preWriteRawReversals = durability.getRawRevokedReversals()
            let preWriteRawWatermarks = durability.getRawChainNegativeWatermarks()
            let preWriteRawUpgraded = durability.getRawUpgradedTransactionIDs()
            let preWriteRawRevokedIDs = durability.getRawRevokedTransactionIDs()
            let preWriteRawRevokedMeta = durability.getRawRevokedTransactionMeta()
            for txID in repairIDs {
                let pending = pendingPersistenceByID[txID] ?? []
                if pending.contains(.reversals) || touchedItemIDs.contains(txID) {
                    if let expectedDate = revokedReversals[txID] {
                        let ok = preWriteRawReversals[txID].map {
                            $0.timeIntervalSince1970 >= expectedDate.timeIntervalSince1970 - Self.dateOrderingEpsilon
                        } ?? false
                        if !ok {
                            newlyRecordedReversals[txID] = expectedDate
                        }
                    } else if preWriteRawReversals[txID] != nil && pending.contains(.reversals) {
                        removedReversalIDs.insert(txID)
                    }
                }
                if pending.contains(.watermarks) || upgradedTransactionIDs.contains(txID) {
                    if pending.contains(.watermarks) {
                        for (key, expectedWM) in chainNegativeWatermarks where expectedWM.id == txID {
                            if !Self.chainWatermarkSatisfies(stored: preWriteRawWatermarks[key], expected: expectedWM) {
                                newlyRecordedChainWatermarks[key] = expectedWM
                            }
                        }
                        for (key, rawWM) in preWriteRawWatermarks where rawWM.id == txID && chainNegativeWatermarks[key] == nil {
                            removedChainWatermarkKeys.insert(key)
                        }
                    }
                    if upgradedTransactionIDs.contains(txID) && !preWriteRawUpgraded.contains(txID) {
                        newlyUpgradedIDs.insert(txID)
                    }
                }
                if pending.contains(.tombstones) {
                    if revokedTransactionIDs.contains(txID) {
                        if let expectedMeta = revokedTransactionMeta[txID] {
                            if !preWriteRawRevokedIDs.contains(txID)
                                || !Self.revokedMetaSatisfies(stored: preWriteRawRevokedMeta[txID], expected: expectedMeta) {
                                newlyRevokedIDs.insert(txID)
                                newlyRevokedMeta[txID] = expectedMeta
                            }
                        }
                    } else if preWriteRawRevokedIDs.contains(txID) || preWriteRawRevokedMeta[txID] != nil {
                        reversedRevokedIDs.insert(txID)
                    }
                }
            }
        }

        // 先写元数据（含 productID）再写原始 ID 集合，并同步落盘链负水位线与墓碑解除记录（R8 P0-2 / P1-1 / R5 P0-3）。
        if !newlyRevokedMeta.isEmpty { durability.recordRevokedTransactionMeta(newlyRevokedMeta) }
        if !newlyRevokedIDs.isEmpty { durability.recordRevokedTransactionIDs(newlyRevokedIDs) }
        if !reversedRevokedIDs.isEmpty {
            durability.removeRevokedTransactionIDs(reversedRevokedIDs)
            durability.removeRevokedTransactionMeta(reversedRevokedIDs)
        }
        if !newlyRecordedReversals.isEmpty {
            durability.recordRevokedReversals(newlyRecordedReversals)
        }
        if !removedReversalIDs.isEmpty {
            durability.removeRevokedReversals(removedReversalIDs)
        }
        if !newlyRecordedChainWatermarks.isEmpty {
            durability.recordChainNegativeWatermarks(newlyRecordedChainWatermarks)
        }
        if !removedChainWatermarkKeys.isEmpty {
            durability.removeChainNegativeWatermarks(removedChainWatermarkKeys)
        }
        if !newlyObservedGraceDeadlines.isEmpty {
            durability.recordKnownGraceDeadlines(newlyObservedGraceDeadlines)
        }
        if !newlyUpgradedIDs.isEmpty {
            durability.recordUpgradedTransactionIDs(newlyUpgradedIDs)
        }

        // 由未触达的逐来源离线证据 + 遗留无来源映射的离线订阅统一推导剩余离线订阅集合（R5 P1-1）。
        let offlineSubsFromSources: Set<String> = Set(offlineSources.compactMap { storageKey -> String? in
            guard let entry = priorPersistedSources[storageKey],
                  subscriptionProductIDSet.contains(entry.productID) else { return nil }
            if removedPersistedSourceKeys.contains(storageKey) { return nil }
            if let id = entry.id, revokedTransactionIDs.contains(id) { return nil }
            if isPersistedSourceGraceExpired(entry, now: now) { return nil }
            return entry.productID
        })
        let offlineSubs = offlineSubsFromSources.union(legacyOfflineSubs)

        let verifiedRecordProductIDs = Set(records.values.compactMap { rec -> String? in
            isRecordExpired(rec, now: now) ? nil : rec.productID
        })
        let purchased = verifiedRecordProductIDs.union(offlineSubs).union(preservedLifetimeIDs)

        let activeSubscriptionRecords = records.values.filter { record in
            record.productType == .autoRenewable && !isRecordExpired(record, now: now)
        }
        let hasSubscription = !activeSubscriptionRecords.isEmpty
        let bestSubscriptionRecord = activeSubscriptionRecords.max { Self.recordPrecedes($0, $1) }
        let active: Transaction? = bestSubscriptionRecord?.transaction
            ?? activeSubscriptionRecords.compactMap(\.transaction).last
        let trial: Bool = hasSubscription
            ? (bestSubscriptionRecord?.isTrial ?? activeSubscriptionRecords.contains(where: \.isTrial))
            : false

        // 先使用 raw 写旧分键（不中途篡改已提交账本），再统一构造并精确回读完整原子账本（R6 P1-2）。
        writeLegacyLastValidPurchases(purchased)
        let lifetime = !lifetimePurchases(from: purchased).isEmpty
        writeLegacyLifetimeEntitlement(lifetime)

        purchasedProductIDs = purchased
        offlineCachedSubscriptionIDs = offlineSubs
        offlineCachedSources = offlineSources
        activeEntitlementRecords = records
        activeTransaction = active
        entitlementHasActiveSubscription = hasSubscription
        entitlementIsTrial = trial

        // 最后一个有效订阅消失（含完整空快照替代原有订阅或待清除义务重试）时清理订阅验证时间（R8 P1-2 / R6 P1-7）；
        // 部分扫描（currentSnapshot && !complete）绝不允许续写全局验证时间（R7 P1-4）。
        let allowValidationWriteForContext = complete || !currentSnapshot
        let shouldClearValidationTime = !hasSubscription
            && offlineSubs.isEmpty
            && (revokedSubscription || hadPreviousSubscription || removedAnySubscription || forceValidationClearFromPending)
        let shouldWriteValidationTime = !shouldClearValidationTime
            && allowValidationWriteForContext
            && (forceValidationWriteFromPending
                || (complete && !revokedSubscription)
                || (!currentSnapshot && addedPositiveSubscription
                    && (offlineSubs.isEmpty
                        || lastValidationTime == nil
                        || (priorLedger != nil && priorLedger?.lastSubscriptionValidationTime == nil))))

        // 统一 concrete PurchaseCache 与自定义缓存附属层的提交、精确回读与版本晋升规则（R8 P0-1 / P0-3 / P0-6 / P1-2 / P1-4）。
        var failedObligations: PendingPersistenceObligations = []
        let purchasesOK = purchaseCache.getLastValidPurchases() == purchased
        if !purchasesOK { failedObligations.insert(.purchases) }

        let lifetimeOK: Bool
        if durability.isConcretePurchaseCache {
            lifetimeOK = purchaseCache.hasLifetimeEntitlement() == lifetime
        } else {
            lifetimeOK = lifetime
                ? (purchaseCache.hasLifetimeEntitlement() || !lifetimePurchases(from: purchaseCache.getLastValidPurchases()).isEmpty)
                : (!purchaseCache.hasLifetimeEntitlement() && lifetimePurchases(from: purchaseCache.getLastValidPurchases()).isEmpty)
        }
        if !lifetimeOK { failedObligations.insert(.lifetime) }

        let rawRevokedIDs = durability.getRawRevokedTransactionIDs()
        let rawStoredMeta = durability.getRawRevokedTransactionMeta()
        let tombstonesOK = newlyRevokedIDs.isSubset(of: rawRevokedIDs)
            && newlyRevokedMeta.allSatisfy { id, expected in
                Self.revokedMetaSatisfies(stored: rawStoredMeta[id], expected: expected)
            }
            && reversedRevokedIDs.isDisjoint(with: rawRevokedIDs)
            && reversedRevokedIDs.allSatisfy { rawStoredMeta[$0] == nil }
            && reversedRevokedIDs.isDisjoint(with: durability.getRevokedTransactionIDs())
        if !tombstonesOK { failedObligations.insert(.tombstones) }

        let rawWatermarks = durability.getRawChainNegativeWatermarks()
        let rawUpgradedIDs = durability.getRawUpgradedTransactionIDs()
        let watermarksOK = newlyRecordedChainWatermarks.allSatisfy { key, expected in
            Self.chainWatermarkSatisfies(stored: rawWatermarks[key], expected: expected)
        } && removedChainWatermarkKeys.allSatisfy { key in
            rawWatermarks[key] == nil
        } && newlyUpgradedIDs.isSubset(of: rawUpgradedIDs)
        if !watermarksOK { failedObligations.insert(.watermarks) }

        let rawReversals = durability.getRawRevokedReversals()
        let reversalsOK = newlyRecordedReversals.allSatisfy { id, expectedDate in
            rawReversals[id].map { $0.timeIntervalSince1970 >= expectedDate.timeIntervalSince1970 - Self.dateOrderingEpsilon } ?? false
        } && removedReversalIDs.allSatisfy { id in
            rawReversals[id] == nil
        }
        if !reversalsOK { failedObligations.insert(.reversals) }

        let expectedVersions = persistActiveSourceVersions(
            complete: complete,
            keepUnpersisted: !(purchasesOK && lifetimeOK && tombstonesOK),
            removedSourceKeys: removedPersistedSourceKeys
        )
        let historyOK = !durability.isConcretePurchaseCache
            || newlyAddedSubIDs.isSubset(of: purchaseCache.getSubscriptionHistory())
        if !historyOK { failedObligations.insert(.history) }

        let rawStoredSources = durability.getRawActiveSourceVersions()
        let versionsOK = Self.persistedSourceVersionMapsEqual(rawStoredSources, expectedVersions)
        if !versionsOK { failedObligations.insert(.versions) }

        let corePersisted = purchasesOK && lifetimeOK && tombstonesOK && watermarksOK && reversalsOK && historyOK && versionsOK

        // 严格 5 步原子提交顺序（R9 P0-7 / R8 P0-6 / P1-2）：
        // (1) 核心分键已全部回读确认；
        // (2) 清除验证时间立即执行（始终 fail-closed）；
        // (3) 先写并精确回读账本；
        // (4) 再写并精确回读原始版本键（namespaceVersion / snapshotEpoch）；
        // (5) 最后才写新验证时间 T1；任一步失败均不发布未确认的 T1，并回滚账本验证时间为先前已确认值。
        let priorConfirmedValidationTime = confirmedLedgerValidationTime(
            priorLedger: priorLedger,
            hasActiveOrOfflineSub: hasSubscription || !offlineSubs.isEmpty,
            wroteValidationDate: nil,
            clearedValidation: shouldClearValidationTime
        )

        var validationClearOK = true
        if shouldClearValidationTime {
            writeLegacyLastValidationTime(nil)
            validationClearOK = purchaseCache.getLastValidationTime() == nil
            if !validationClearOK { failedObligations.insert(.validationTimeClear) }
        }

        let candidateValidationDate: Date? = (corePersisted && validationClearOK && shouldWriteValidationTime) ? Date() : nil
        let targetLedgerValidationTime = (hasSubscription || !offlineSubs.isEmpty)
            ? (candidateValidationDate ?? priorConfirmedValidationTime)
            : nil
        let canAdvanceVersionsInLedger = corePersisted && validationClearOK
        let ledgerEpoch = (complete && canAdvanceVersionsInLedger) ? targetEpoch : currentBaseEpoch
        let ledgerVersion = canAdvanceVersionsInLedger ? targetNamespaceVersion : currentBaseVersion
        let currentResetGen = max(durability.getResetGeneration(), priorLedger?.resetGeneration ?? 0)
        let sortedUpgradedIDs = Array(upgradedTransactionIDs).sorted()
        let expectedLedger = PurchaseCache.EntitlementLedger(
            namespaceVersion: ledgerVersion,
            snapshotEpoch: ledgerEpoch,
            purchases: Array(purchased).sorted(),
            hasExplicitLifetimeDecision: true,
            hasLifetime: lifetime,
            sources: expectedVersions,
            revokedMeta: revokedTransactionMeta,
            knownGraceDeadlines: knownGraceDeadlines,
            lastSubscriptionValidationTime: targetLedgerValidationTime,
            chainNegativeWatermarks: chainNegativeWatermarks,
            revokedReversals: revokedReversals,
            upgradedTransactionIDs: sortedUpgradedIDs,
            resetGeneration: currentResetGen
        )
        durability.setEntitlementLedger(expectedLedger)
        let ledgerOK = Self.entitlementLedgerMatches(durability.getEntitlementLedger(), expected: expectedLedger)
        if !ledgerOK { failedObligations.insert(.ledger) }

        var versionKeysOK = false
        if corePersisted && validationClearOK && ledgerOK {
            durability.setNamespaceVersion(targetNamespaceVersion)
            let nsOK = durability.getRawNamespaceVersion() >= targetNamespaceVersion
            var epOK = true
            if complete && nsOK {
                durability.setSnapshotEpoch(targetEpoch)
                epOK = durability.getRawSnapshotEpoch() >= targetEpoch
            }
            versionKeysOK = nsOK && epOK
            if !versionKeysOK {
                failedObligations.insert(.ledger)
            }
        }

        var writtenValidationDate: Date? = nil
        var validationWriteOK = true
        if shouldWriteValidationTime {
            if corePersisted && validationClearOK && ledgerOK && versionKeysOK, let candidateValidationDate {
                writeLegacyLastValidationTime(candidateValidationDate)
                let ok = Self.datesEqual(purchaseCache.getLastValidationTime(), candidateValidationDate)
                if ok {
                    writtenValidationDate = candidateValidationDate
                } else {
                    validationWriteOK = false
                    failedObligations.insert(.validationTimeWrite)
                }
            } else {
                validationWriteOK = false
                failedObligations.insert(.validationTimeWrite)
            }
        }

        let validationOK = validationClearOK && validationWriteOK

        // 若已在账本写入预备的 T1 或新来源独立验证时间，但后续版本键或原始验证时间键写入失败，
        // 将账本验证时间与各来源独立验证时间统一回滚为先前已确认值，确保绝不发布未确认的 T1（R11 P1-4 / R9 P0-7）。
        let hasNewSourceVerifiedAt = expectedVersions.contains { key, entry in
            entry.lastVerifiedAt != nil && !Self.datesEqual(entry.lastVerifiedAt, priorLedger?.sources[key]?.lastVerifiedAt)
        }
        if ledgerOK && (candidateValidationDate != nil || hasNewSourceVerifiedAt) && !(versionKeysOK && validationWriteOK) {
            var rolledBackSources: [String: PurchaseCache.PersistedSourceVersion] = [:]
            for (k, src) in expectedVersions {
                rolledBackSources[k] = PurchaseCache.PersistedSourceVersion(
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
                    lastVerifiedAt: priorLedger?.sources[k]?.lastVerifiedAt
                )
            }
            let rollbackLedger = PurchaseCache.EntitlementLedger(
                namespaceVersion: versionKeysOK ? ledgerVersion : currentBaseVersion,
                snapshotEpoch: versionKeysOK ? ledgerEpoch : currentBaseEpoch,
                purchases: Array(purchased).sorted(),
                hasExplicitLifetimeDecision: true,
                hasLifetime: lifetime,
                sources: rolledBackSources,
                revokedMeta: revokedTransactionMeta,
                knownGraceDeadlines: knownGraceDeadlines,
                lastSubscriptionValidationTime: priorConfirmedValidationTime,
                chainNegativeWatermarks: chainNegativeWatermarks,
                revokedReversals: revokedReversals,
                upgradedTransactionIDs: sortedUpgradedIDs,
                resetGeneration: currentResetGen
            )
            durability.setEntitlementLedger(rollbackLedger)
        }

        var persisted = corePersisted && validationOK && ledgerOK && versionKeysOK
        if persisted {
            localNamespaceVersion = targetNamespaceVersion
            if complete { localSnapshotEpoch = targetEpoch }
            // 仅在持久化、原始版本键与验证时间全部确认回读后，才将内存活跃记录标记为已确认提交并晋升版本（R8 P0-1 / P0-3）。
            for key in activeEntitlementRecords.keys {
                if var rec = activeEntitlementRecords[key] {
                    rec.isPersistedInSharedStore = true
                    rec.observedAtNamespaceVersion = targetNamespaceVersion
                    if complete {
                        rec.observedAtSnapshotEpoch = targetEpoch
                    }
                    activeEntitlementRecords[key] = rec
                }
            }
        }

        // 按交易与具体未满足义务更新待重试记录：逐项核验磁盘原始键，绝不无条件清除未验证的 .watermarks / .reversals（R9 P0-6 / R8 P1-2）。
        if persisted {
            var satisfied: PendingPersistenceObligations = [.purchases, .lifetime, .versions, .ledger]
            if shouldWriteValidationTime && writtenValidationDate != nil {
                satisfied.insert(.validationTimeWrite)
            }
            if shouldClearValidationTime || ((!hasSubscription && offlineSubs.isEmpty) && purchaseCache.getLastValidationTime() == nil) {
                satisfied.insert(.validationTimeClear)
            }
            let currentHistory = purchaseCache.getSubscriptionHistory()
            let currentRawRevoked = durability.getRawRevokedTransactionIDs()
            let currentRawMeta = durability.getRawRevokedTransactionMeta()
            let currentRawWatermarks = durability.getRawChainNegativeWatermarks()
            let currentRawUpgraded = durability.getRawUpgradedTransactionIDs()
            let currentRawReversals = durability.getRawRevokedReversals()
            var nextPending: [UInt64: PendingPersistenceObligations] = [:]
            for (txID, obligations) in pendingPersistenceByID {
                var remaining = obligations.subtracting(satisfied)
                let isDeadTx = revokedTransactionIDs.contains(txID) || upgradedTransactionIDs.contains(txID)
                if remaining.contains(.validationTimeWrite) && (isDeadTx || shouldClearValidationTime) {
                    remaining.remove(.validationTimeWrite)
                }
                if remaining.contains(.validationTimeClear) && hasSubscription {
                    remaining.remove(.validationTimeClear)
                }
                if remaining.contains(.tombstones) {
                    if revokedTransactionIDs.contains(txID) {
                        let metaOK = revokedTransactionMeta[txID].map {
                            Self.revokedMetaSatisfies(stored: currentRawMeta[txID], expected: $0)
                        } ?? (currentRawMeta[txID] != nil)
                        if currentRawRevoked.contains(txID) && metaOK {
                            remaining.remove(.tombstones)
                        }
                    } else if !currentRawRevoked.contains(txID) && currentRawMeta[txID] == nil {
                        // 撤销解除删除方向：原始撤销 ID 与元数据均已清除即可解除待办（R11 P1-2）。
                        remaining.remove(.tombstones)
                    }
                }
                if remaining.contains(.watermarks) {
                    let matchingWMs = chainNegativeWatermarks.filter { $0.value.id == txID }
                    let allMatch = matchingWMs.allSatisfy { key, expected in
                        Self.chainWatermarkSatisfies(stored: currentRawWatermarks[key], expected: expected)
                    }
                    let upgradedSatisfied = !upgradedTransactionIDs.contains(txID) || currentRawUpgraded.contains(txID)
                    if allMatch && upgradedSatisfied {
                        remaining.remove(.watermarks)
                    }
                }
                if remaining.contains(.reversals) {
                    if let expectedDate = revokedReversals[txID] {
                        if let storedDate = currentRawReversals[txID],
                           storedDate.timeIntervalSince1970 >= expectedDate.timeIntervalSince1970 - Self.dateOrderingEpsilon {
                            remaining.remove(.reversals)
                        }
                    } else if currentRawReversals[txID] == nil {
                        remaining.remove(.reversals)
                    }
                }
                if remaining.contains(.history) {
                    let prodForTx = records.values.first(where: { $0.id == txID })?.productID
                        ?? persistedSourceVersions.values.first(where: { $0.id == txID })?.productID
                    if isDeadTx || (prodForTx != nil && (!durability.isConcretePurchaseCache || currentHistory.contains(prodForTx!))) {
                        remaining.remove(.history)
                    }
                }
                if !remaining.isEmpty {
                    nextPending[txID] = remaining
                }
            }
            pendingPersistenceByID = nextPending
            // 仅在交易交付路径（!currentSnapshot，存在 finish() 风险）中要求本交易无剩余未满足义务；
            // 部分 currentEntitlements 扫描绝不调用 finish() 且始终向上抛 failedVerification，应保留未满足义务待后续交付重试（R8 P1-2 / R7 P1-4）。
            if !currentSnapshot && touchedItemIDs.contains(where: { !(pendingPersistenceByID[$0] ?? []).isEmpty }) {
                persisted = false
            }
        } else {
            let obligationsToRecord: PendingPersistenceObligations = failedObligations.isEmpty ? [.purchases] : failedObligations
            for txID in touchedItemIDs {
                pendingPersistenceByID[txID, default: []].formUnion(obligationsToRecord)
            }
        }

        if persisted {
            if currentSnapshot {
                zeroPriceLifetimeProductIDs = freshSnapshotZeroPriceIDs.intersection(
                    activeZeroPriceLifetimeProductIDs(from: records, now: now)
                )
            } else {
                zeroPriceLifetimeProductIDs = activeZeroPriceLifetimeProductIDs(from: records, now: now)
            }
            if complete && currentSnapshot {
                hasVerifiedCurrentEntitlements = true
            }
            if revokedAnyInBatch {
                hasVerifiedRevocation = true
            } else if complete && currentSnapshot {
                hasVerifiedRevocation = false
            }
        } else {
            zeroPriceLifetimeProductIDs = []
        }

        // 若主要有效订阅替换为了另一来源/交易，立即清除旧订阅的已验证续订意图与宽限状态（R9 P1-5 / R11 P1-6）。
        if hasSubscription {
            let bestChanged = renewalInfoVerified
                && (bestSubscriptionRecord?.key != renewalMetadataSourceKey || bestSubscriptionRecord?.id != renewalMetadataTransactionID)
            if !hadPreviousSubscription || bestChanged {
                renewalInfoVerified = false
                entitlementWillAutoRenew = true
                renewalMetadataSourceKey = nil
                renewalMetadataTransactionID = nil
                renewalMetadataSignedDate = nil
                if subscriptionGroupStatus == .inGracePeriod && !(bestSubscriptionRecord?.provenByCurrentEntitlements ?? false) {
                    subscriptionGroupStatus = .subscribed
                }
            }
        } else {
            renewalMetadataSourceKey = nil
            renewalMetadataTransactionID = nil
            renewalMetadataSignedDate = nil
        }
        reconcileDerivedGroupStatusAfterMutation(
            revokedAnySubscription: revokedSubscription,
            removedAnySubscription: removedAnySubscription || hadPreviousSubscription,
            complete: complete
        )
        calculateUserStatusFromPurchases()
        guard persisted else { throw PersistenceError.writeFailed }
        return ApplyEntitlementsOutcome(didMutate: true, appliedRevocation: appliedRevocation)
    }

    func handleOfflineValidation() async {
        guard !Task.isCancelled else { return }
        applyOfflineValidationSynchronously()
    }

    private func applyOfflineValidationSynchronously() {
        let now = Date()
        entitlementRevision += 1
        zeroPriceLifetimeProductIDs = []
        entitlementHasActiveSubscription = false
        entitlementIsTrial = false
        activeTransaction = nil
        activeEntitlementRecords.removeAll()
        offlineCachedSubscriptionIDs.removeAll()
        offlineCachedSources.removeAll()

        loadEffectiveRevokedAndUpgradedFromDurability()
        persistedSourceVersions = durability.getActiveSourceVersions()
        knownGraceDeadlines = durability.getKnownGraceDeadlines()
        let rawResetGen = durability.getRawResetGeneration()
        localSnapshotEpoch = durability.getSnapshotEpoch()
        localNamespaceVersion = durability.getNamespaceVersion()
        localNamespaceResetGeneration = NamespaceResetRegistry.shared.generation(for: config.namespace)
        let rawLedger = durability.getEntitlementLedger()
        let isPostResetStaleOrMissingLedger = rawResetGen > 0
            && (rawLedger == nil || rawResetGen > rawLedger!.resetGeneration)
        let ledger: PurchaseCache.EntitlementLedger? = isPostResetStaleOrMissingLedger ? nil : rawLedger
        if isPostResetStaleOrMissingLedger {
            persistedSourceVersions = [:]
        }

        var rawCached = isPostResetStaleOrMissingLedger
            ? Set<String>()
            : purchaseCache.getLastValidPurchases().intersection(catalog.allProductIDs)
        if let ledger {
            rawCached.formIntersection(Set(ledger.purchases))
        }
        let explicitLifetimeDenied = isPostResetStaleOrMissingLedger || isExplicitLifetimeDenied(
            ledger: ledger,
            hasNewerEpoch: false,
            latestPersistedPurchases: rawCached
        )
        let hasExplicitLifetimeDecision = isPostResetStaleOrMissingLedger
            || durability.hasExplicitLifetimeDecision
            || (ledger?.hasExplicitLifetimeDecision ?? false)
        var persistedLifetimeFlag = purchaseCache.hasLifetimeEntitlement()
        if !durability.isConcretePurchaseCache,
           let ledger,
           ledger.hasExplicitLifetimeDecision && ledger.hasLifetime,
           !lifetimePurchases(from: rawCached).isEmpty {
            persistedLifetimeFlag = true
        }
        if explicitLifetimeDenied {
            persistedLifetimeFlag = false
        }

        var candidateProducts = rawCached
        if persistedLifetimeFlag {
            candidateProducts.formUnion(lifetimeProductIDSet)
        }
        var revokedProductsFromPersisted: Set<String> = []
        var graceExpiredProductsFromPersisted: Set<String> = []
        for productID in candidateProducts {
            let status = evaluatePersistedProductStatus(productID, persistedSources: persistedSourceVersions, now: now)
            if status.isRevoked {
                revokedProductsFromPersisted.insert(productID)
            } else if status.isGraceExpired {
                graceExpiredProductsFromPersisted.insert(productID)
            }
        }
        if !revokedProductsFromPersisted.isDisjoint(with: lifetimeProductIDSet) {
            persistedLifetimeFlag = false
            purchaseCache.setLifetimeEntitlement(false)
        }

        var cachedPurchases = rawCached
            .subtracting(revokedProductsFromPersisted)
            .subtracting(graceExpiredProductsFromPersisted)
        if explicitLifetimeDenied {
            cachedPurchases.subtract(lifetimeProductIDSet)
        }
        if cachedPurchases != purchaseCache.getLastValidPurchases().intersection(catalog.allProductIDs) {
            purchaseCache.setLastValidPurchases(cachedPurchases)
        }

        let cachedLifetimePurchases = lifetimePurchases(from: cachedPurchases)
        let cachedSubscriptionPurchases = subscriptionPurchases(from: cachedPurchases)
        let allowLifetimeSeeding = !hasExplicitLifetimeDecision && revokedProductsFromPersisted.isDisjoint(with: lifetimeProductIDSet)
        seedDurableEvidence(from: cachedPurchases, allowLifetimeSeeding: allowLifetimeSeeding)

        let hasDurableLifetimeFlag = persistedLifetimeFlag || (allowLifetimeSeeding && purchaseCache.hasLifetimeEntitlement())
        let cachedStatus = purchaseCache.getCachedUserStatus()
        let hadPurchaseHistory = hadSubscriptionHistory()
            || !cachedPurchases.isEmpty
            || (cachedStatus != nil && cachedStatus != .newUser)
        let globalProtection = globalOfflineProtectionStatus(ledger: ledger, now: now)
        let protection = effectiveOfflineProtectionStatus(ledger: ledger, now: now)

        let liveOfflineSources = Set(persistedSourceVersions.compactMap { storageKey, entry -> String? in
            guard cachedSubscriptionPurchases.contains(entry.productID) else { return nil }
            if let id = entry.id, revokedTransactionIDs.contains(id) || upgradedTransactionIDs.contains(id) { return nil }
            if isPersistedSourceGraceExpired(entry, now: now) { return nil }
            let srcProtected = sourceOwnOfflineProtection(storageKey: storageKey, entry: entry, now: now).isProtected
            guard srcProtected || globalProtection.isProtected else { return nil }
            return storageKey
        })
        let protectedSubProductIDsFromSources = Set(liveOfflineSources.compactMap { persistedSourceVersions[$0]?.productID })
        let legacyUnmappedSubs = cachedSubscriptionPurchases.filter { productID in
            globalProtection.isProtected && !persistedSourceVersions.values.contains(where: { $0.productID == productID })
        }
        let effectiveOfflineSubs = protectedSubProductIDsFromSources.union(legacyUnmappedSubs)
        let effectiveRestoredCached = cachedLifetimePurchases.union(effectiveOfflineSubs)

        if hasDurableLifetimeFlag || (allowLifetimeSeeding && !cachedLifetimePurchases.isEmpty) {
            let lifetimeIDs = cachedLifetimePurchases.isEmpty ? lifetimeProductIDSet : cachedLifetimePurchases
            let keepOfflineSubs = protection.isProtected && subscriptionGroupStatus != .revoked && !effectiveOfflineSubs.isEmpty
            let restored = keepOfflineSubs ? effectiveRestoredCached.union(lifetimeIDs) : lifetimeIDs
            self.purchasedProductIDs = restored
            self.offlineCachedSubscriptionIDs = keepOfflineSubs ? effectiveOfflineSubs : []
            self.offlineCachedSources = keepOfflineSubs ? liveOfflineSources : []
            purchaseCache.setLastValidPurchases(restored)
            purchaseCache.setLifetimeEntitlement(true)
            if !protection.isProtected {
                self.lastValidationTime = nil
            }
            self.userStatus = .activeSubscriber
            self.saveCachedUserStatus()
        } else if subscriptionGroupStatus == .revoked {
            purchaseCache.clearVolatileCache()
            self.purchasedProductIDs = []
            self.offlineCachedSubscriptionIDs = []
            self.offlineCachedSources = []
            self.userStatus = hadPurchaseHistory ? .expiredSubscriber : .newUser
            self.saveCachedUserStatus()
        } else if protection.isProtected && !effectiveRestoredCached.isEmpty {
            self.purchasedProductIDs = effectiveRestoredCached
            self.offlineCachedSubscriptionIDs = effectiveOfflineSubs
            self.offlineCachedSources = liveOfflineSources
            if let cachedStatus {
                self.userStatus = cachedStatus
            } else {
                self.userStatus = purchaseCache.inferUserStatusFromPurchases()
            }
            self.saveCachedUserStatus()
        } else {
            purchaseCache.clearVolatileCache()
            self.purchasedProductIDs = []
            self.offlineCachedSubscriptionIDs = []
            self.offlineCachedSources = []
            self.userStatus = hadPurchaseHistory ? .expiredSubscriber : .newUser
            self.saveCachedUserStatus()
        }
    }

    // MARK: - Public API

    public func restoreEntitlementsSilently() async {
        let entryResetEpoch = resetEpoch
        do {
            try await updateUserPurchases()
            guard !Task.isCancelled, resetEpoch == entryResetEpoch else { return }
            await updateUserStatus(refreshPurchases: false)
        } catch {
            // Cancellation and incomplete verification must not replace the last committed snapshot.
            storeLog.info("Silent entitlement refresh did not complete: \(String(describing: error), privacy: .public)")
        }
    }

    public func checkUserEligibility() async -> UserOfferEligibility {
        await updateOfferEligibility()
        switch userStatus {
        case .newUser:
            // 按各具体商品已验证资格集合筛选，不以任意无关商品的 isEligibleForIntroOffer 解锁不合格商品（P2-04）。
            if let freeTrial = OfferStrategy.newUserFreeTrial(from: self) {
                return .eligible(.introductory(freeTrial))
            } else if let firstMonthOffer = OfferStrategy.newUserFirstMonth(from: self) {
                return .eligible(.introductory(firstMonthOffer))
            } else if let seasonal = OfferStrategy.seasonalDiscount(from: self) {
                return .eligible(.introductory(seasonal))
            } else {
                return .ineligible
            }
        case .expiredSubscriber, .cancelledSubscriber:
            if await canReceivePromotionalOffer(), let winBack = OfferStrategy.winBackOffer(from: self) {
                return .eligible(.promotional(winBack))
            } else {
                return .ineligible
            }
        case .activeSubscriber:
            if await shouldOfferRetention(), let retention = OfferStrategy.retentionOffer(from: self) {
                return .eligible(.promotional(retention))
            } else {
                return .ineligible
            }
        case .trialUser:
            return .ineligible
        }
    }

    private nonisolated static func computeEligibleIntroProductIDs(from snapshotProducts: [Product]) async -> Set<String> {
        var computed: Set<String> = []
        for product in snapshotProducts where product.type == .autoRenewable {
            if Task.isCancelled { return computed }
            if let subscription = product.subscription, subscription.introductoryOffer != nil {
                let isEligible = await subscription.isEligibleForIntroOffer
                if isEligible { computed.insert(product.id) }
            }
        }
        return computed
    }

    private func updateOfferEligibility(
        expectedGeneration: Int? = nil,
        expectedResetEpoch: Int? = nil
    ) async {
        let resetAtEntry = expectedResetEpoch ?? resetEpoch
        let genAtEntry = expectedGeneration ?? productsLoadGeneration
        let computed = await Self.computeEligibleIntroProductIDs(from: products)
        guard !Task.isCancelled,
              resetEpoch == resetAtEntry,
              productsLoadGeneration == genAtEntry else { return }
        eligibleIntroductoryOfferProductIDs = computed
    }

    private func recomputeCurrentOfferSynchronously() {
        switch userStatus {
        case .newUser:
            if let freeTrial = OfferStrategy.newUserFreeTrial(from: self) {
                currentOffer = .introductory(freeTrial)
            } else if let firstMonthOffer = OfferStrategy.newUserFirstMonth(from: self) {
                currentOffer = .introductory(firstMonthOffer)
            } else if let seasonal = OfferStrategy.seasonalDiscount(from: self) {
                currentOffer = .introductory(seasonal)
            } else {
                currentOffer = .none
            }
        case .expiredSubscriber, .cancelledSubscriber:
            if PromotionalOfferPolicy.canSurfaceOffer(hasSigner: promotionalOfferSigner != nil, status: userStatus),
               let winBack = OfferStrategy.winBackOffer(from: self) {
                currentOffer = .promotional(winBack)
            } else {
                currentOffer = .none
            }
        case .activeSubscriber:
            if PromotionalOfferPolicy.canSurfaceOffer(hasSigner: promotionalOfferSigner != nil, status: userStatus),
               let tx = activeTransaction,
               let exp = tx.expirationDate,
               let days = Calendar.current.dateComponents([.day], from: Date(), to: exp).day,
               days <= 7 && days > 0,
               let retention = OfferStrategy.retentionOffer(from: self) {
                currentOffer = .promotional(retention)
            } else {
                currentOffer = .none
            }
        case .trialUser:
            currentOffer = .none
        }
    }

    private func canReceivePromotionalOffer() async -> Bool {
        return PromotionalOfferPolicy.canSurfaceOffer(hasSigner: promotionalOfferSigner != nil, status: userStatus)
    }

    private func shouldOfferRetention() async -> Bool {
        guard PromotionalOfferPolicy.canSurfaceOffer(hasSigner: promotionalOfferSigner != nil, status: userStatus) else {
            return false
        }
        guard let transaction = activeTransaction, let expirationDate = transaction.expirationDate else { return false }
        let days = Calendar.current.dateComponents([.day], from: Date(), to: expirationDate).day ?? 0
        return days <= 7 && days > 0
    }

    private func optimizeCurrentOffer(
        expectedGeneration: Int? = nil,
        expectedResetEpoch: Int? = nil
    ) async {
        let resetAtEntry = expectedResetEpoch ?? resetEpoch
        let resetRegistryAtEntry = NamespaceResetRegistry.shared.generation(for: config.namespace)
        let genAtEntry = expectedGeneration ?? productsLoadGeneration
        let eligibility = await checkUserEligibility()
        guard !Task.isCancelled,
              resetEpoch == resetAtEntry,
              NamespaceResetRegistry.shared.generation(for: config.namespace) == resetRegistryAtEntry,
              productsLoadGeneration == genAtEntry else { return }
        switch eligibility {
        case .eligible(let offer): self.currentOffer = offer
        case .ineligible, .unknown: self.currentOffer = .none
        }
    }

    public func purchaseSubscription(_ type: SubscriptionType, applying offerOverride: OfferType? = nil) async throws {
        try Task.checkCancellation()
        clearLoginCooldown()
        let product: Product
        do {
            product = try await fetchProduct(for: type)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw normalizeStoreError(error, recordLoginCooldown: false)
        }
        guard product.type == .autoRenewable else { throw StoreError.productNotFound }
        try Task.checkCancellation()

        // 显式请求促销/优惠码/介绍性优惠时严格校验并 fail closed；
        // 未显式传 offerOverride 时，不将属于其他计划或失效的隐式 currentOffer 泄漏到本次购买。
        let effectiveOffer: OfferType
        let isExplicitOffer: Bool
        if let offerOverride {
            effectiveOffer = offerOverride
            isExplicitOffer = true
        } else if case .promotional(let promo) = currentOffer,
                  promotionalOfferSigner == nil || promotionalStoreOffer(for: product, promotionalOffer: promo) == nil {
            effectiveOffer = .none
            isExplicitOffer = false
        } else {
            effectiveOffer = currentOffer
            isExplicitOffer = false
        }

        let purchaseOptions = try await purchaseOptions(
            for: product,
            type: type,
            offer: effectiveOffer,
            isExplicitOffer: isExplicitOffer
        )
        try Task.checkCancellation()
        let result: Product.PurchaseResult
        do {
            result = try await storeKitService.purchase(product, options: purchaseOptions)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw normalizeStoreError(error, recordLoginCooldown: false)
        }
        try await handlePurchaseResult(result)
    }

    /// 已加载商品里、当前用户符合资格的 Win-Back 优惠，按 StoreKit 给出资格的顺序。
    @available(iOS 18.0, macOS 15.0, tvOS 18.0, watchOS 11.0, *)
    public var eligibleWinBackOffers: [AppStoreWinBackOffer] {
        var offers: [AppStoreWinBackOffer] = []
        for type in SubscriptionType.allCases {
            guard let id = try? catalogProductID(for: type),
                  let subscription = products.first(where: { $0.id == id })?.subscription else { continue }
            for offer in subscription.winBackOffers {
                guard let offerID = offer.id, eligibleWinBackOfferIDs.contains(offerID) else { continue }
                offers.append(AppStoreWinBackOffer(
                    id: offerID, subscriptionType: type, displayPrice: offer.displayPrice,
                    price: offer.price, period: OfferPeriod(offer.period), periodCount: max(1, offer.periodCount)
                ))
            }
        }
        return offers.sorted {
            (eligibleWinBackOfferIDs.firstIndex(of: $0.id) ?? .max) < (eligibleWinBackOfferIDs.firstIndex(of: $1.id) ?? .max)
        }
    }

    /// 以 Win-Back 优惠购买。资格已失效或商品上找不到这条优惠时抛 `.offerNotAvailable`，绝不退回原价购买。
    @available(iOS 18.0, macOS 15.0, tvOS 18.0, watchOS 11.0, *)
    public func purchaseWinBack(_ offer: AppStoreWinBackOffer) async throws {
        try Task.checkCancellation()
        // 核验跨实例重置与共享缓存状态，防止另一实例重置后使用过期 Win-Back 资格（R11 P1-7）。
        syncSharedNamespaceCacheState(now: Date())
        clearLoginCooldown()
        guard eligibleWinBackOfferIDs.contains(offer.id) else { throw StoreError.offerNotAvailable }
        let product: Product
        do {
            product = try await fetchProduct(for: offer.subscriptionType)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw normalizeStoreError(error, recordLoginCooldown: false)
        }
        guard product.type == .autoRenewable else { throw StoreError.productNotFound }
        // fetchProduct 可能触发重载或经历跨实例重置，下单前再次同步并核验资格与取消态（R11 P1-7 / P2-05 / P1-12）。
        try Task.checkCancellation()
        syncSharedNamespaceCacheState(now: Date())
        guard eligibleWinBackOfferIDs.contains(offer.id) else { throw StoreError.offerNotAvailable }
        guard let storeOffer = product.subscription?.winBackOffers.first(where: { $0.id == offer.id }) else {
            throw StoreError.offerNotAvailable
        }
        let result: Product.PurchaseResult
        do {
            result = try await storeKitService.purchase(product, options: [.winBackOffer(storeOffer)])
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw normalizeStoreError(error, recordLoginCooldown: false)
        }
        try await handlePurchaseResult(result)
    }

    public func purchaseLifetime(_ type: LifetimePurchase) async throws {
        try Task.checkCancellation()
        clearLoginCooldown()
        let id = try catalogProductID(for: type)
        // 与 supports() 共用同一套非重叠目录有效性判断，避免下单成功但交付被拒（P1-6）。
        guard lifetimeProductIDSet.contains(id) else { throw StoreError.productNotFound }
        let product: Product
        do {
            product = try await fetchProduct(byID: id)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw normalizeStoreError(error, recordLoginCooldown: false)
        }
        guard product.type == .nonConsumable else { throw StoreError.productNotFound }
        try Task.checkCancellation()
        let result: Product.PurchaseResult
        do {
            result = try await storeKitService.purchase(product, options: [])
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw normalizeStoreError(error, recordLoginCooldown: false)
        }
        try await handlePurchaseResult(result)
    }

    public func restorePurchases() async throws {
        try Task.checkCancellation()
        let entryResetEpoch = resetEpoch
        let entryResetRegistryGen = NamespaceResetRegistry.shared.generation(for: config.namespace)
        clearLoginCooldown()
        do {
            try await storeKitService.sync()
            try Task.checkCancellation()
            guard resetEpoch == entryResetEpoch,
                  NamespaceResetRegistry.shared.generation(for: config.namespace) == entryResetRegistryGen else {
                throw CancellationError()
            }
            try await updateUserPurchases(forceRestart: true)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // 若在 sync 期间已被本实例或跨实例 clearOfflineCache() 重置，禁止落盘冷却时间并转为 CancellationError（R11 P1-7 / test16）。
            guard resetEpoch == entryResetEpoch,
                  NamespaceResetRegistry.shared.generation(for: config.namespace) == entryResetRegistryGen else {
                throw CancellationError()
            }
            throw normalizeStoreError(error)
        }
        try Task.checkCancellation()
        guard resetEpoch == entryResetEpoch,
              NamespaceResetRegistry.shared.generation(for: config.namespace) == entryResetRegistryGen else {
            throw CancellationError()
        }
        await updateUserStatus(refreshPurchases: false)
        try Task.checkCancellation()
        guard resetEpoch == entryResetEpoch,
              NamespaceResetRegistry.shared.generation(for: config.namespace) == entryResetRegistryGen else {
            throw CancellationError()
        }
        await optimizeCurrentOffer()
    }

    public func forceRefreshPurchases() async {
        let entryResetEpoch = resetEpoch
        do {
            try await updateUserPurchases()
            guard !Task.isCancelled, resetEpoch == entryResetEpoch else { return }
            await updateUserStatus(refreshPurchases: false)
        } catch is CancellationError { return
        } catch StoreError.failedVerification { return
        } catch is PersistenceError { return
        } catch {
            guard !Task.isCancelled, resetEpoch == entryResetEpoch else { return }
            await handleOfflineValidation()
        }
        guard !Task.isCancelled, resetEpoch == entryResetEpoch else { return }
        await optimizeCurrentOffer()
    }

    public func reloadProducts() async throws {
        try Task.checkCancellation()
        let entryResetEpoch = resetEpoch
        let entryResetRegistryGen = NamespaceResetRegistry.shared.generation(for: config.namespace)
        do {
            try await loadProducts(forceRefresh: true)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw normalizeStoreError(error)
        }
        try Task.checkCancellation()
        guard resetEpoch == entryResetEpoch,
              NamespaceResetRegistry.shared.generation(for: config.namespace) == entryResetRegistryGen else {
            throw CancellationError()
        }
        await optimizeCurrentOffer()
    }

    public func setPromotionalOfferSigner(_ signer: PromotionalOfferSigning?) {
        promotionalOfferSigner = signer
        promotionalOfferSignerGeneration &+= 1
        loadPromotionalOffers()
        if signer == nil, case .promotional = currentOffer {
            currentOffer = .none
        }
    }

    public func getOfflineProtectionStatus() -> (isProtected: Bool, remainingTime: TimeInterval?) {
        let now = Date()
        pruneExpiredNonGraceRecords(now: now)
        guard entitlementHasActiveSubscription || !offlineCachedSubscriptionIDs.isEmpty else {
            return (false, nil)
        }
        return effectiveOfflineProtectionStatus(ledger: durability.getEntitlementLedger(), now: now)
    }

    /// 同步清空持久化缓存与全部内存权益状态。manager 为 @MainActor，直接在当前上下文重置，
    /// 不派发新任务，确保调用返回后状态立即一致。
    public func clearOfflineCache() {
        resetEpoch += 1
        entitlementRevision += 1
        scanRequestRevision += 1
        groupStatusRequestCounter &+= 1
        lastPublishedGroupStatusRequestID = groupStatusRequestCounter
        renewalMetadataSourceKey = nil
        renewalMetadataTransactionID = nil
        renewalMetadataSignedDate = nil
        notifiedRefundedTransactionIDs.removeAll()
        if let activeRefresh = activeEntitlementRefresh {
            activeEntitlementRefresh = nil
            lifecycle.setActiveRefresh(nil)
            activeRefresh.abandonAndCancel(superseded: false)
        }
        if let activeLoad = activeProductsLoad {
            productsLoadGeneration += 1
            activeProductsLoad = nil
            lifecycle.setProductsLoadCancel(nil)
            activeLoad.cancelUnderlying()
        }
        lifecycle.setPostDeliveryRefreshTask(nil)
        // 先在账本尚存时推进原始版本键与进程内重置代数，再清理主缓存，并以真实回读值更新本地版本（R8 P0-4 / R9 P0-5）。
        _ = durability.advanceEpochsForReset()
        purchaseCache.clearAllCache()
        localSnapshotEpoch = durability.getRawSnapshotEpoch()
        localNamespaceVersion = durability.getRawNamespaceVersion()
        localNamespaceResetGeneration = NamespaceResetRegistry.shared.generation(for: config.namespace)
        purchasedProductIDs = []
        zeroPriceLifetimeProductIDs = []
        hasVerifiedCurrentEntitlements = false
        hasVerifiedRevocation = false
        offlineCachedSubscriptionIDs = []
        offlineCachedSources.removeAll()
        activeEntitlementRecords.removeAll()
        // 保留已验证撤销的全局交易 ID 墓碑、独立升级 ID、链负水位线与墓碑解除记录，防止清理缓存后旧回调重放（test06 / R11 P0-2 / R8 P0-2 / R9 P0-3）。
        upgradedTransactionIDs.removeAll()
        persistedSourceVersions.removeAll()
        knownGraceDeadlines.removeAll()
        pendingPersistenceByID.removeAll()
        revokedReversals = durability.getRevokedReversals()
        chainNegativeWatermarks = durability.getChainNegativeWatermarks()
        upgradedTransactionIDs = durability.getUpgradedTransactionIDs()
        upgradedTransactionIDs.formUnion(chainNegativeWatermarks.values.compactMap { $0.isUpgraded ? $0.id : nil })
        userStatus = .newUser
        activeTransaction = nil
        currentOffer = .none
        subscriptionGroupStatus = .expired
        entitlementHasActiveSubscription = false
        entitlementIsTrial = false
        entitlementWillAutoRenew = true
        renewalInfoVerified = false
        eligiblePromotionalOffers = []
        eligibleIntroductoryOfferProductIDs = []
        eligibleWinBackOfferIDs = []
    }

    public func startPeriodicRefundCheck() {
        let delayNanoseconds = Self.clampedDelayNanoseconds(config.refundCheckDelay)
        let ownerRef = WeakManagerRef(self)
        let task = Task {
            if delayNanoseconds > 0 {
                do {
                    try await Task.sleep(nanoseconds: delayNanoseconds)
                } catch {
                    return
                }
            }
            if Task.isCancelled { return }
            // 在同步 MainActor 片段内完成前置判断，释放强引用后再走统一的弱引用替代跟随路径（test17 / R6 P1-8）。
            let entryResetEpoch: Int? = await MainActor.run {
                guard let owner = ownerRef.value, !Task.isCancelled else { return nil }
                let hasEvidence = !owner.purchaseCache.getLastValidPurchases().isEmpty || owner.purchaseCache.hasLifetimeEntitlement()
                guard hasEvidence else { return nil }
                guard owner.purchaseCache.shouldCheckOnForeground() else { return nil }
                if let lastValidation = owner.lastValidationTime {
                    let elapsed = Date().timeIntervalSince(lastValidation)
                    if elapsed >= 0 && elapsed < owner.config.foregroundRefundCheckInterval { return nil }
                }
                owner.lastForegroundCheckTime = Date()
                return owner.resetEpoch
            }
            guard let entryResetEpoch, !Task.isCancelled else { return }
            do {
                try await Self.runSharedRefreshFollowingSupersede(
                    ownerRef: ownerRef,
                    forceRestart: false,
                    entryResetEpoch: entryResetEpoch
                )
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await Self.refreshMetadataWithoutRetainingOwner(
                ownerRef: ownerRef,
                expectedResetEpoch: entryResetEpoch,
                expectedGeneration: nil,
                expectedRevision: nil,
                recalculateStatus: true,
                optimizeOffer: true
            )
        }
        lifecycle.setRefundCheckTask(task)
    }

    // MARK: - Marketing campaign triggers
    // 已移除空的 win-back / retention campaign 触发方法：它们只是重新计算状态、不提供任何行为，
    // 属于应用专属埋点/营销入口，不应出现在 UI 无关的公开库中。

#if canImport(UIKit) && !os(watchOS) && !os(tvOS)
    public func presentOfferCodeRedemption(in windowScene: UIWindowScene) async throws {
        try Task.checkCancellation()
        let entryResetEpoch = resetEpoch
        do {
            try await AppStore.presentOfferCodeRedeemSheet(in: windowScene)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw normalizeStoreError(error)
        }
        guard !Task.isCancelled, resetEpoch == entryResetEpoch else { return }
        // 强制发起晚于兑换页返回的新鲜扫描并重算报价（P2-05）。
        do {
            try await updateUserPurchases(forceRestart: true)
            guard !Task.isCancelled, resetEpoch == entryResetEpoch else { return }
            await updateUserStatus(refreshPurchases: false)
            guard !Task.isCancelled, resetEpoch == entryResetEpoch else { return }
            await optimizeCurrentOffer()
        } catch {
            storeLog.info("Post-redemption entitlement refresh did not complete: \(String(describing: error), privacy: .public)")
        }
    }
#endif

    public func checkFamilySharingStatus() async -> Bool {
        pruneExpiredNonGraceRecords(now: Date())
        if activeEntitlementRecords.values.contains(where: { $0.ownershipType == .familyShared }) {
            return true
        }
        guard let transaction = activeTransaction else { return false }
        return transaction.ownershipType == .familyShared
    }

    public func getSubscriptionStatus() async -> Product.SubscriptionInfo.Status? {
        do {
            let verifiedStatuses = try await fetchAllVerifiedSubscriptionStatuses()
            return selectPrioritizedStatus(from: verifiedStatuses)
        } catch {
            storeLog.error("Failed to read subscription status: \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    public func willRenewAutomatically() async -> Bool {
        guard let status = await getSubscriptionStatus() else { return false }
        do {
            let renewalInfo = try checkVerified(status.renewalInfo)
            return renewalInfo.willAutoRenew
        } catch {
            storeLog.error("Failed to verify renewal info: \(String(describing: error), privacy: .public)")
            return false
        }
    }

    public func getExpirationDate() async -> Date? {
        pruneExpiredNonGraceRecords(now: Date())
        return activeTransaction?.expirationDate
    }

    public func getNextBillingDate() async -> Date? {
        pruneExpiredNonGraceRecords(now: Date())
        return activeTransaction?.expirationDate
    }

    // MARK: - Convenience helpers for App UI

    public func getProductPrice(_ type: SubscriptionType) -> String? { getFormattedPrice(for: type) }

    public func getProductLocalizedDescription(_ type: SubscriptionType) -> String? {
        do {
            let id = try catalogProductID(for: type)
            return products.first(where: { $0.id == id })?.description
        } catch {
            #if DEBUG
            print("[StoreKitManager] catalogProductID(for:) failed in getProductLocalizedDescription: \(error)")
            #endif
            return nil
        }
    }

    public func getFormattedPrice(for type: SubscriptionType) -> String? {
        do {
            let id = try catalogProductID(for: type)
            if let product = products.first(where: { $0.id == id }) { return pricingFormatter.getFormattedPrice(for: product) }
            return nil
        } catch {
            #if DEBUG
            print("[StoreKitManager] catalogProductID(for:) failed in getFormattedPrice: \(error)")
            #endif
            return nil
        }
    }

    public func getFormattedPrice(for type: LifetimePurchase) -> String? {
        do {
            let id = try catalogProductID(for: type)
            if let product = products.first(where: { $0.id == id }) { return pricingFormatter.getFormattedPrice(for: product) }
            return nil
        } catch {
            #if DEBUG
            print("[StoreKitManager] catalogProductID(for:) failed in getFormattedPrice(lifetime): \(error)")
            #endif
            return nil
        }
    }

    public func getPriceValue(for type: SubscriptionType) -> Double? {
        do {
            let id = try catalogProductID(for: type)
            guard let product = products.first(where: { $0.id == id }) else { return nil }
            return pricingFormatter.getFormattedPriceValue(for: product)
        } catch {
            #if DEBUG
            print("[StoreKitManager] catalogProductID(for:) failed in getPriceValue: \(error)")
            #endif
            return nil
        }
    }

    public func getPriceValue(for type: LifetimePurchase) -> Double? {
        do {
            let id = try catalogProductID(for: type)
            guard let product = products.first(where: { $0.id == id }) else { return nil }
            return pricingFormatter.getFormattedPriceValue(for: product)
        } catch {
            #if DEBUG
            print("[StoreKitManager] catalogProductID(for:) failed in getPriceValue(lifetime): \(error)")
            #endif
            return nil
        }
    }

    public func calculateLifetimeSavings(for lifetimePlan: LifetimePurchase) -> PricingComparison? {
        guard let lifetimePrice = getPriceValue(for: lifetimePlan), let yearlyPrice = getPriceValue(for: .yearly) else { return nil }
        return pricingFormatter.calculateLifetimeSavings(lifetimePrice: lifetimePrice, yearlyPrice: yearlyPrice)
    }

    public func formatCurrency(_ value: Double) -> String { pricingFormatter.formatCurrency(value) }

    // MARK: - Price Comparison Helpers

    public func getMonthlyEquivalentPrice(for type: SubscriptionType) -> String? {
        guard type == .yearly, let yearlyProduct = product(for: .yearly) else { return nil }
        return pricingFormatter.monthlyEquivalent(for: yearlyProduct)
    }

    public func getYearlySavings() -> String? {
        guard let yearlyPrice = getPriceValue(for: .yearly),
              let monthlyPrice = getPriceValue(for: .monthly),
              let percentage = pricingFormatter.yearlySavingsPercentage(monthlyPrice: monthlyPrice, yearlyPrice: yearlyPrice),
              percentage > 0 else {
            return nil
        }
        return String(format: "%.0f%%", percentage)
    }

    public func getYearlySavingsAmount() -> String? {
        guard let yearlyProduct = product(for: .yearly),
              let monthlyProduct = product(for: .monthly) else {
            return nil
        }
        // 使用商品自带的 StoreKit Decimal 与 priceFormatStyle，避免设备 Locale 与店面币种不一致（P2-14）。
        let baseline = monthlyProduct.price * Decimal(12)
        guard baseline > 0, yearlyProduct.price >= 0 else { return nil }
        let savings = baseline - yearlyProduct.price
        guard savings > 0 else { return nil }
        return savings.formatted(yearlyProduct.priceFormatStyle)
    }

    public func hasValidSubscription() -> Bool {
        pruneExpiredNonGraceRecords(now: Date())
        if subscriptionGroupStatus == .revoked { return false }
        if entitlementHasActiveSubscription {
            return proAccessState().grantsAccess
        }
        // 混合持有终身 + 离线宽限内订阅时，即使 proAccessState() 优先返回 .lifetime，也应如实报告存在有效订阅（test19）。
        return hasOfflineEvidence()
    }

    public func proAccessState() -> ProAccessState {
        _ = entitlementRevision // Track cache-backed changes through Observation as well.
        pruneExpiredNonGraceRecords(now: Date())
        // 经纯函数解析器决定访问状态：撤销永远拒绝且优先于离线宽限；终身证据优先。
        let facts = EntitlementFacts(
            hasActiveSubscription: entitlementHasActiveSubscription,
            hasLifetime: hasDurableLifetime(),
            isTrial: entitlementIsTrial,
            willAutoRenew: resolvedWillAutoRenew(hasActiveSubscription: entitlementHasActiveSubscription),
            hadSubscriptionHistory: hadSubscriptionHistory(),
            renewalState: subscriptionGroupStatus,
            hasOfflineEvidence: hasOfflineEvidence()
        )
        return EntitlementStateResolver.accessState(from: facts)
    }

    public func canAccessProFeatures() -> Bool {
        proAccessState().grantsAccess
    }

    /// 本地存在「一旦校验成功即可恢复」的权益证据。
    public var hasLocalRestorableEntitlementEvidence: Bool {
        if !purchaseCache.getLastValidPurchases().intersection(catalog.allProductIDs).isEmpty { return true }
        if purchaseCache.hasLifetimeEntitlement() { return true }
        return canAccessProFeatures()
    }

    // MARK: - Helpers to map type -> Product

    public func productID(for type: SubscriptionType) throws -> String {
        try catalog.productID(for: type)
    }

    public func productID(for type: LifetimePurchase) throws -> String {
        try catalog.productID(for: type)
    }

    public func product(for type: SubscriptionType) -> Product? {
        do {
            let id = try catalogProductID(for: type)
            return products.first { $0.id == id }
        } catch {
            #if DEBUG
            print("[StoreKitManager] catalogProductID(for:) failed in product(for: SubscriptionType): \(error)")
            #endif
            return nil
        }
    }

    public func product(for type: LifetimePurchase) -> Product? {
        do {
            let id = try catalogProductID(for: type)
            return products.first { $0.id == id }
        } catch {
            #if DEBUG
            print("[StoreKitManager] catalogProductID(for:) failed in product(for: LifetimePurchase): \(error)")
            #endif
            return nil
        }
    }

    public func hasEligibleIntroductoryOffer(for type: SubscriptionType) -> Bool {
        do {
            let id = try catalogProductID(for: type)
            return eligibleIntroductoryOfferProductIDs.contains(id)
        } catch {
            #if DEBUG
            print("[StoreKitManager] catalogProductID(for:) failed in hasEligibleIntroductoryOffer: \(error)")
            #endif
            return false
        }
    }

    // MARK: - Purchase Handling

    private func handlePurchaseResult(_ result: Product.PurchaseResult) async throws {
        switch result {
        case .success(let verification):
            try await deliverTransaction(verification.mapEntitlement()) {
                if case .verified(let transaction) = verification { await transaction.finish() }
            }
        case .userCancelled: throw StoreError.userCancelled
        case .pending: throw StoreError.pending
        @unknown default: throw StoreError.unknown
        }
    }
}

// MARK: - Private Helpers

@available(iOS 17.0, macOS 14.0, watchOS 10.0, tvOS 17.0, *)
extension StoreKitManager {
    private func catalogProductID(for type: SubscriptionType) throws -> String {
        do {
            return try catalog.productID(for: type)
        } catch {
            throw StoreError.productNotFound
        }
    }

    private func catalogProductID(for type: LifetimePurchase) throws -> String {
        do {
            return try catalog.productID(for: type)
        } catch {
            throw StoreError.productNotFound
        }
    }

    private func fetchProduct(for type: SubscriptionType) async throws -> Product {
        let id = try catalogProductID(for: type)
        return try await fetchProduct(byID: id)
    }

    private func fetchProduct(byID id: String) async throws -> Product {
        try Task.checkCancellation()
        if let product = products.first(where: { $0.id == id }) { return product }
        try await loadProducts()
        try Task.checkCancellation()
        if let product = products.first(where: { $0.id == id }) { return product }
        try await loadProducts(forceRefresh: true)
        try Task.checkCancellation()
        if let product = products.first(where: { $0.id == id }) { return product }
        throw StoreError.productNotFound
    }

    private func purchaseOptions(
        for product: Product,
        type _: SubscriptionType,
        offer: OfferType?,
        isExplicitOffer: Bool
    ) async throws -> Set<Product.PurchaseOption> {
        guard let offer else { return [] }
        switch offer {
        case .promotional(let promotionalOffer):
            // 显式请求促销优惠时必须 fail closed：缺签名者、缺匹配 StoreKit offer、签名不匹配、签名器代次变化或签名失败
            // 都抛出 `.offerNotAvailable`，绝不退回原价购买（生产与测试统一经 runSerializedWithCurrentSigner 核验代次，R9 P2-1）。
            guard promotionalOfferSigner != nil else {
                throw StoreError.offerNotAvailable
            }
            guard let storeOffer = promotionalStoreOffer(for: product, promotionalOffer: promotionalOffer) else {
                throw StoreError.offerNotAvailable
            }
            let expectedOfferID = storeOffer.id
            do {
                let signature = try await invokeSignerSerialized(product: product, offer: storeOffer)
                guard let expectedOfferID,
                      signature.offerID == expectedOfferID else {
                    throw StoreError.offerNotAvailable
                }
                let option = Product.PurchaseOption.promotionalOffer(
                    offerID: signature.offerID,
                    keyID: signature.keyIdentifier,
                    nonce: signature.nonce,
                    signature: signature.signature,
                    timestamp: signature.timestamp
                )
                return Set([option])
            } catch is CancellationError {
                throw CancellationError()
            } catch let storeError as StoreError {
                throw storeError
            } catch {
                throw StoreError.offerNotAvailable
            }
        case .offerCode:
            // Offer codes must be redeemed through presentOfferCodeRedemption(in:), never silently purchased at full price.
            if isExplicitOffer {
                throw StoreError.invalidOfferCode
            }
            return []
        case .introductory(let requestedIntro):
            if isExplicitOffer {
                guard let subscription = product.subscription,
                      let storeIntro = subscription.introductoryOffer,
                      await subscription.isEligibleForIntroOffer else {
                    throw StoreError.offerNotAvailable
                }
                guard Self.introductoryOfferMatches(requested: requestedIntro, storeOffer: storeIntro) else {
                    throw StoreError.offerNotAvailable
                }
            }
            return []
        case .none:
            return []
        }
    }

    /// 核对显式请求的介绍性优惠与 StoreKit 商品实际介绍性优惠（模式、周期及明确传入的展示价均须一致，R11 P1-10）。
    internal static func introductoryOfferMatches(
        requested: IntroductoryOffer,
        storeMode: Product.SubscriptionOffer.PaymentMode,
        storePeriod: OfferPeriod,
        storeDisplayPrice: String
    ) -> Bool {
        switch (requested, storeMode) {
        case (.freeTrial(let reqPeriod), .freeTrial):
            return reqPeriod == storePeriod
        case (.payAsYouGo(let reqPrice, let reqPeriod), .payAsYouGo):
            return reqPeriod == storePeriod && (reqPrice.isEmpty || reqPrice == storeDisplayPrice)
        case (.payUpFront(let reqPrice, let reqPeriod), .payUpFront):
            return reqPeriod == storePeriod && (reqPrice.isEmpty || reqPrice == storeDisplayPrice)
        default:
            return false
        }
    }

    private static func introductoryOfferMatches(
        requested: IntroductoryOffer,
        storeOffer: Product.SubscriptionOffer
    ) -> Bool {
        introductoryOfferMatches(
            requested: requested,
            storeMode: storeOffer.paymentMode,
            storePeriod: OfferPeriod(storeOffer.period),
            storeDisplayPrice: storeOffer.displayPrice
        )
    }

    /// 按签名器实例全局串行化外部 `PromotionalOfferSigning` 调用，并统一经 `runSerializedWithCurrentSigner`
    /// 核验签名器代次，消除生产购买路径与测试路径的重复判断（R9 P2-1 / R4 P2-3）。
    private func invokeSignerSerialized(
        product: Product,
        offer: Product.SubscriptionOffer
    ) async throws -> PromotionalOfferSignature {
        try await runSerializedWithCurrentSigner { currentSigner in
            try await currentSigner.signingInfo(for: product, offer: offer)
        }
    }

    /// 供生产促销签名与并发回归测试共用的按签名器实例全局串行执行入口（R4 P2-3 / R8 P1-8）。
    func runSerializedWithCurrentSigner<T: Sendable>(
        _ operation: @escaping @Sendable (any PromotionalOfferSigning) async throws -> T
    ) async throws -> T {
        guard let signer = promotionalOfferSigner else {
            throw StoreError.offerNotAvailable
        }
        let expectedSignerGeneration = promotionalOfferSignerGeneration
        let result = try await runSerialized(with: signer, operation: operation)
        try Task.checkCancellation()
        guard promotionalOfferSigner != nil,
              promotionalOfferSignerGeneration == expectedSignerGeneration else {
            throw StoreError.offerNotAvailable
        }
        return result
    }

    private func runSerialized<T: Sendable>(
        with signer: any PromotionalOfferSigning,
        operation: @escaping @Sendable (any PromotionalOfferSigning) async throws -> T
    ) async throws -> T {
        let key = SignerSerializationRegistry.key(for: signer)
        let signerBox = UncheckedBox(value: signer)
        return try await SignerSerializationRegistry.shared.enqueue(forKey: key) {
            try await operation(signerBox.value)
        }
    }

    private func promotionalStoreOffer(for product: Product, promotionalOffer: PromotionalOffer) -> Product.SubscriptionOffer? {
        promotionalStoreOffer(for: product, promotionalOfferID: promotionalOffer.offerID)
    }

    private func promotionalStoreOffer(for product: Product, promotionalOfferID: String) -> Product.SubscriptionOffer? {
        return product.subscription?.promotionalOffers.first(where: { $0.id == promotionalOfferID })
    }
}

// MARK: - Promotional Offer Policy

/// 促销优惠展示策略：未配置签名者时一律不展示 win-back/retention，
/// 因为促销购买需要服务端 JWS 签名，无法签名时只能 fail closed。
enum PromotionalOfferPolicy {
    static func canSurfaceOffer(hasSigner: Bool, status: UserSubscriptionStatus) -> Bool {
        guard hasSigner else { return false }
        return status == .expiredSubscriber || status == .cancelledSubscriber || status == .activeSubscriber
    }
}

// MARK: - Store Errors

/// 稳定的错误 case，不含 `LocalizedError` 与面向宿主的本地化文案。
/// 宿主应用负责把 case 映射为面向用户的本地化展示文本。
public enum StoreError: Error, Sendable {
    case failedVerification
    case productNotFound
    case userCancelled
    case pending
    case invalidOfferCode
    case offerNotAvailable
    case subscriptionExpired
    case familySharingNotSupported
    case networkError
    case unknown
}

// MARK: - Subscription Group Status
public enum RenewalState: Equatable, Sendable { case subscribed, expired, inBillingRetryPeriod, inGracePeriod, revoked }

public enum ProAccessState: Equatable, Sendable {
    case none
    case lifetime
    case subscription(RenewalState)
    case offlineProtected
}

public extension ProAccessState {
    var grantsAccess: Bool {
        switch self {
        case .none:
            return false
        case .lifetime, .offlineProtected:
            return true
        case .subscription(let state):
            switch state {
            case .subscribed, .inGracePeriod, .inBillingRetryPeriod:
                return true
            case .expired, .revoked:
                return false
            }
        }
    }
}
