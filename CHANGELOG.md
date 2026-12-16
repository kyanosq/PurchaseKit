# CHANGELOG

遵循 [Semantic Versioning](https://semver.org/)。版本策略见 [DELIVERY.md](DELIVERY.md)：
`0.x.y` 期间，任何公共 API、**行为**或持久化键的破坏性变更都提升 minor 版本。

## 0.4.2（2026-12-16）

- **原子账本与持久化安全（经 11 轮深度形式化审查与修复）**：
  - 引入单键原子权益账本 `EntitlementLedger`、对称 fail-closed 来源交集与 5 步严格提交回读顺序（核心分键 -> 验证时间清理 -> 原子账本 -> 原始版本键 -> 验证时间写入与失败回滚）；自定义 `PurchaseCacheProtocol` 通过命名空间化 `PersistentSidecarDurabilityStore` 获得跨重建、跨值类型与跨重启的同等保护（且不迁移宿主旧键）。
  - 新增独立的 `upgradedTransactionIDsKey`、`chainNegativeWatermarksKey`、`revokedReversalsKey`、`knownGraceDeadlinesKey` 与 `resetGenerationKey`，杜绝旧正交易重放、同链历史升级丢失、单键删失败冷启动重播买断及普通完整快照版本滞后误判为重置；支持逐来源独立 `lastVerifiedAt` 离线保护窗口与 `10µs` 统一时间容差。
  - `updateSubscriptionGroupStatus()` 跨全部订阅组拉取并按单调请求序号与共享重置代数裁决发布权，同交易续订签名（`renewalInfo.signedDate`）在 `.inGracePeriod` / `.expired` / `.inBillingRetryPeriod` / `.subscribed` 间统一对称比较，禁止跨交易 ID 或跨主要来源污染续订意图，并在本实例/跨实例重置期间仍持久化已验证交易的撤销墓碑。
- **并发、取消与生命周期修复**：
  - 单飞刷新 `SharedEntitlementRefresh` 在调用 `currentEntitlements()` 开流前同步捕获修订号、快照纪元、命名空间版本与进程内重置代数（`NamespaceResetRegistry`），通过 `WaiterCancellationGate` 原子协调取消与等待者注册，支持跨重置代次退役旧流与替代扫描跟随；挂起等待期间均不强持有 `self`，释放外部引用后可立即 `deinit`。
  - `SignerSerializationRegistry` 与 `ProductsLoadFlight` 将排队等待取消与底层执行解耦：取消排队调用方立即抛出 `CancellationError`，不阻塞等待前序请求，同时严格保持签名器非重入串行语义。
  - `initTask` 并发独立执行商品加载与静默权益校验，`deliverTransaction` 后台异步刷新非必需元数据并修正重试通知去重。
- **购买与缓存边界修复**：
  - 隔离离线订阅缓存 `offlineCachedSubscriptionIDs` 与已验证记录；显式 `.introductory` 核对模式、周期与明确传入展示价；显式 `.offerCode` / `.promotional` / `purchaseWinBack` 严格 fail-closed 并在下单前同步跨实例重置状态；统一购买路径错误映射（`normalizeStoreError`）与 `OfferStrategy` 同类日历周期精确折扣换算；`PurchaseCache` 使用 `ContinuousClock` 单调时钟上界（无 `systemUptime`），通过隐私清单审计。
- **Swift 6 & 全平台兼容 & 验证**：
  - 生产目标通过 Swift 6 Debug / Release 严格并发零警告编译，通过 macOS / iOS Simulator / watchOS / tvOS 四平台零告警类型检查；231 项单元测试在本地 macOS 与 Mac Studio iOS Simulator 全部 0 失败通过（18 项需宿主 App 的 StoreKit 集成测试按既定规则跳过）。

## 0.4.1（2026-12-16）

- 修复冷启动延迟初始化竞态、迟到旧交易按 `productID` 误删活跃订阅、登录冷却误拦非交互式 `currentEntitlements` 刷新、二次冷启动丢失过期订阅者身份与时钟回拨缺陷（后续已被 `0.4.2` 完整替代）。

## 0.4.0（2026-10-11）

- 新增 App Store Win-Back 优惠（iOS 18 起，无需服务器签名）：`eligibleWinBackOfferIDs` 从已验证续订信息读资格，
  `eligibleWinBackOffers` 给出资格内的结构化优惠（`AppStoreWinBackOffer`），`purchaseWinBack(_:)` 以该优惠购买，
  资格失效或找不到优惠时抛 `.offerNotAvailable`，不退回原价。只有新增 API，现有行为不变。
- 与已有的签名促销 `PromotionalOffer.winBack` 无关：那条仍需 `PromotionalOfferSigning`。
- 消费者验证：待 ShiftAlarm 接入召回付费墙后补；本包单元测试（`swift test`）191 条无失败，18 条集成测试因无宿主 App 按既有判据跳过。

## 0.3.0（2026-10-03）

- 购买成功回调与交易监听直接交付已验证权益：缓存可回读、可观察授权已发布之后才 finish；未验证/未知商品/缓存失败保留重投。
- ID 与状态共用一次扫描；取消或被更新状态取代的扫描不提交。部分验证保留既有权益，不续写全局校验时间。
- 完整快照缺失、退款和撤销清除终身授权；订阅历史继续保留。商品 catalog 以外的 ID 不授予 Pro。
- 没有加载商品元数据也能交付订阅；宿主观察统一授权入口，避免只看商品 ID 的分裂状态。
- 新增 [接入与防踩坑文档](docs/purchase-integration.md)，替换下面旧版本不正确的验证/finish 建议。
- 回归测试直接覆盖生产交付与快照提交函数，宿主测试验证仍须按 DELIVERY 执行。

- 消费者验证：NoteIt（iOS 18.5 模拟器，有宿主 App + `SKTestSession`）实测商品加载、静默刷新、
  订阅购买后授权、恢复购买均通过。
- 已知：同一环境下 Apple 的 `Product.SubscriptionInfo.status` 单次可达 30–90 秒，静默刷新会等它；
  这是 StoreKit 本地测试环境的表现，真机 / Sandbox 需另行确认。

## 0.2.1

- 回前台改为非交互式权益刷新，不自动调用 `AppStore.sync()`。

## 0.2.0

公共 API 未变；权益判定的**行为**变了两处，按策略提升 minor。

### 修复

- **一条无法验证的交易不再废掉整批权益。**
  `calculateUserStatusFromPurchases` / `updateUserPurchases` / `restoreEntitlementsSilently`
  过去在枚举 `Transaction.currentEntitlements` 时对每条调用 `try checkVerified(_:)`，
  单条 JWS 验证失败会当场抛出、退出整个 `for await`，把排在它前后的**已验证**购买一起丢掉，
  然后落到「按离线处理」的分支上靠缓存维持——缓存宽限期一过，持有有效订阅的用户就真的失去访问权限。
  丢多少还取决于坏交易在流里的位置，而顺序不由调用方决定。
  该版本改为逐条跳过，但仍把部分结果当完整结果；现已在 Unreleased 修正。

- 该版本曾对未验证的自动续订与非消耗型交易调用 finish。此策略现已撤回：
  不能在未交付权益时结束交易，不能断言验证失败永远不可恢复。
  同时纠正旧说明：空权益序列不等同离线；非续订订阅也在 `currentEntitlements` 的返回范围内。

- **发行版日志不再走 stdout。** `StoreKitManager` 里 9 处无条件 `print` 改为 `os.Logger`
  （`subsystem: "PurchaseKit"`, `category: "Store"`），商品 ID 按 `.private` 打点，
  与 `UserDefaultsProtocol` 已有的做法一致。`PurchaseCache` 的调试日志本就由 `#if DEBUG` 包住，未动。

### 工程

- **`Package.swift` 补齐平台声明**：`macOS 14` / `watchOS 10` / `tvOS 17`，与源码里一直写着的
  `@available(iOS 17.0, macOS 14.0, watchOS 10.0, tvOS 17.0, *)` 对齐。
  此前只声明 `.iOS(.v17)`，其余平台回落到 SwiftPM 的默认部署目标（macOS 10.13），
  `os.Logger`（macOS 11+）无法编译——后果不是「macOS 上不可用」，而是命令行 `swift build` /
  `swift test` **根本跑不起来**，整套单元测试从未进过任何命令行门禁。
  （iOS 之外的平台可编译但未做端到端验证，不作为支持承诺。）

- **`.storekit` 资源定位改用 `Bundle.module`**。SwiftPM 命令行构建把资源包放在 `.xctest` 的
  同级目录而非内部，原先「向每个 bundle 要它自己 Resources 里的 .bundle」的搜索永远扫不到它。

- **集成层判据新增「有无宿主 App」一维**（`StoreKitTestingPlatform.outcome(…, hosted:)` →
  `.skipUnhosted`）。命令行测试进程没有宿主 App，`storekitd` 不下发 `.storekit` 配置，
  空探针是结构性限制而非回归。原有的严格性保持不变：**只有「没有宿主」或「受影响运行时 ∧
  受影响工具链」两种理由能换来跳过，其余空探针一律判失败。**

- 新增 `EntitlementVerificationTests`（8 例）。`swift test` 现为 180 例、18 跳过（集成层）、0 失败。

### 已知未覆盖

上述两条修复的**策略**有确定性测试，**调用点**没有：`Transaction` 只能由 StoreKit 签发，
单元测试造不出 `.unverified(Transaction, _)`。策略与调用点之间只隔一行，但那一行仍需
有宿主 App 的集成环境或真实设备来验证。

## 0.1.1

首个持久公开标签。
