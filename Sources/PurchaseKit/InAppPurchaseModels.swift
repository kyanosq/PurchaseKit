import Foundation
import StoreKit
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Structured offer period

/// UI 无关的优惠周期结构。保留 StoreKit 给出的 value 与 unit，而不是把它压扁成
/// “天数”或一段本地化文案，避免宿主拿到错误的试用长度。
public struct OfferPeriod: Sendable, Equatable {
    public enum Unit: Sendable, Equatable { case day, week, month, year }

    public let value: Int
    public let unit: Unit

    /// value 必须为正；非法周期是数据错误，应尽早暴露而不是被静默接受。
    public init(value: Int, unit: Unit) {
        precondition(value > 0, "OfferPeriod value must be positive")
        self.value = value
        self.unit = unit
    }
}

// MARK: - 购买项目（结构化，不含营销文案）

public enum SubscriptionType: CaseIterable, Sendable {
    case monthly
    case yearly

    @available(iOS 17.0, macOS 14.0, watchOS 10.0, tvOS 17.0, *)
    @MainActor public func price(from storeManager: StoreKitManager) -> String? {
        storeManager.getFormattedPrice(for: self)
    }
}

public enum LifetimePurchase: CaseIterable, Sendable {
    case lifetime

    @available(iOS 17.0, macOS 14.0, watchOS 10.0, tvOS 17.0, *)
    @MainActor public func price(from storeManager: StoreKitManager) -> String? {
        storeManager.getFormattedPrice(for: self)
    }
}

// MARK: - 优惠（保留 ID、原始价格、折扣数据、周期与资格；不含宿主文案）

public enum OfferType: Sendable {
    case introductory(IntroductoryOffer)
    case promotional(PromotionalOffer)
    case offerCode(OfferCode)
    case none
}

/// 介绍性优惠。保留试用/首期付款/预付的价格与周期，不再生成标题、副标题或徽章文案。
public enum IntroductoryOffer: Sendable, Equatable {
    case freeTrial(period: OfferPeriod)
    case payAsYouGo(firstPrice: String, period: OfferPeriod)
    case payUpFront(discountedPrice: String, period: OfferPeriod)
}

/// 促销优惠。保留 id、折扣百分比与周期；签名由宿主服务提供，未签名时不在此处暴露。
public enum PromotionalOffer: Sendable, Equatable {
    case winBack(id: String, discountPercentage: Int, period: OfferPeriod)
    case retention(id: String, discountPercentage: Int, period: OfferPeriod)
    case upgrade(id: String, discountPercentage: Int)

    /// 非 UI 文案访问器：仅暴露 id 供购买链路匹配 StoreKit offer。
    public var offerID: String {
        switch self {
        case .winBack(let id, _, _): return id
        case .retention(let id, _, _): return id
        case .upgrade(let id, _): return id
        }
    }
}

/// App Store Connect 里配置的 Win-Back 优惠（iOS 18 起）。
///
/// 与 `PromotionalOffer.winBack` 不是一回事：那个是需要服务器签名的促销优惠，没有签名者时永远不出现；
/// 这个由 StoreKit 续订信息给出资格（`eligibleWinBackOfferIDs`），购买时不需要签名。
/// 只保留结构化数据，展示文案由宿主负责。
@available(iOS 18.0, macOS 15.0, tvOS 18.0, watchOS 11.0, *)
public struct AppStoreWinBackOffer: Sendable, Equatable {
    public let id: String
    public let subscriptionType: SubscriptionType
    /// StoreKit 本地化好的优惠价，按 `period` 计。
    public let displayPrice: String
    public let price: Decimal
    public let period: OfferPeriod
    /// 优惠价持续几个 `period`。
    public let periodCount: Int
}

/// 优惠码。保留 code、折扣、类型与合作伙伴，不再生成展示标题。
public struct OfferCode: Sendable, Equatable {
    public let code: String
    public let discount: Int
    public let type: OfferCodeType
    public let partner: String?

    public enum OfferCodeType: Sendable, Equatable {
        case percentage(Int)
        case freeMonths(Int)
        case fixedPrice(String)
    }

    public init(code: String, discount: Int, type: OfferCodeType, partner: String?) {
        self.code = code
        self.discount = discount
        self.type = type
        self.partner = partner
    }
}

// MARK: - 用户购买状态和优惠资格

public enum UserSubscriptionStatus: Sendable {
    case newUser
    case activeSubscriber
    case expiredSubscriber
    case cancelledSubscriber
    case trialUser
}

public enum UserOfferEligibility: Sendable {
    case eligible(OfferType)
    case ineligible
    case unknown
}

// MARK: - 优惠策略（从 StoreKit 商品查询结构化数据）

@available(iOS 17.0, macOS 14.0, watchOS 10.0, tvOS 17.0, *)
extension OfferPeriod {
    /// 把 StoreKit 的订阅周期映射为 UI 无关的 OfferPeriod，保留 value 与 unit。
    init(_ period: Product.SubscriptionPeriod) {
        let unit: OfferPeriod.Unit
        switch period.unit {
        case .day: unit = .day
        case .week: unit = .week
        case .month: unit = .month
        case .year: unit = .year
        @unknown default: unit = .day
        }
        self.init(value: max(1, Int(period.value)), unit: unit)
    }
}

@available(iOS 17.0, macOS 14.0, watchOS 10.0, tvOS 17.0, *)
public struct OfferStrategy {
    @MainActor public static func newUserFreeTrial(from storeManager: StoreKitManager) -> IntroductoryOffer? {
        for product in storeManager.products where storeManager.eligibleIntroductoryOfferProductIDs.contains(product.id) {
            if let subscription = product.subscription,
               let introOffer = subscription.introductoryOffer,
               case .freeTrial = introOffer.paymentMode {
                return .freeTrial(period: OfferPeriod(introOffer.period))
            }
        }
        return nil
    }

    @MainActor public static func newUserFirstMonth(from storeManager: StoreKitManager) -> IntroductoryOffer? {
        guard let monthlyProduct = storeManager.product(for: .monthly),
              storeManager.eligibleIntroductoryOfferProductIDs.contains(monthlyProduct.id),
              let subscription = monthlyProduct.subscription,
              let introOffer = subscription.introductoryOffer,
              case .payAsYouGo = introOffer.paymentMode else {
            return nil
        }
        return .payAsYouGo(firstPrice: introOffer.displayPrice, period: OfferPeriod(introOffer.period))
    }

    @MainActor public static func seasonalDiscount(from storeManager: StoreKitManager) -> IntroductoryOffer? {
        guard let yearlyProduct = storeManager.product(for: .yearly),
              storeManager.eligibleIntroductoryOfferProductIDs.contains(yearlyProduct.id),
              let subscription = yearlyProduct.subscription,
              let introOffer = subscription.introductoryOffer,
              case .payUpFront = introOffer.paymentMode else {
            return nil
        }
        return .payUpFront(discountedPrice: introOffer.displayPrice, period: OfferPeriod(introOffer.period))
    }

    @MainActor public static func winBackOffer(from storeManager: StoreKitManager) -> PromotionalOffer? {
        for offer in storeManager.eligiblePromotionalOffers {
            if offer.type == .promotional {
                let totalMonths = normalizedMonths(for: offer.period, periodCount: offer.periodCount)
                if totalMonths >= 1 && totalMonths <= 6, let id = offer.id {
                    let discount = calculateDiscountPercentage(from: offer, storeManager: storeManager)
                    return .winBack(id: id, discountPercentage: discount, period: OfferPeriod(offer.period))
                }
            }
        }
        return nil
    }

    @MainActor public static func retentionOffer(from storeManager: StoreKitManager) -> PromotionalOffer? {
        for offer in storeManager.eligiblePromotionalOffers {
            if offer.type == .promotional {
                let totalMonths = normalizedMonths(for: offer.period, periodCount: offer.periodCount)
                if totalMonths >= 6 && totalMonths <= 12, let id = offer.id {
                    let discount = calculateDiscountPercentage(from: offer, storeManager: storeManager)
                    return .retention(id: id, discountPercentage: discount, period: OfferPeriod(offer.period))
                }
            }
        }
        return nil
    }

    /// 将不同计费周期统一归一化为等效月数，避免 1 年与 1 个月得出相同数值（R11 P2-5）。
    internal static func normalizedMonths(for period: Product.SubscriptionPeriod, periodCount: Int) -> Decimal {
        let count = Decimal(max(1, period.value)) * Decimal(max(1, periodCount))
        switch period.unit {
        case .year: return count * 12
        case .month: return count
        case .week: return count / 4
        case .day: return count / 30
        @unknown default: return 0
        }
    }

    @MainActor private static func calculateDiscountPercentage(from offer: Product.SubscriptionOffer, storeManager: StoreKitManager) -> Int {
        guard let originalProduct = storeManager.products.first(where: { product in
            product.subscription?.promotionalOffers.contains { $0.id == offer.id } ?? false
        }), let basePeriod = originalProduct.subscription?.subscriptionPeriod else {
            return 0
        }
        return computeDiscountPercentage(
            originalPrice: originalProduct.price,
            basePeriod: OfferPeriod(basePeriod),
            offerPrice: offer.price,
            offerPeriod: OfferPeriod(offer.period),
            periodCount: offer.periodCount,
            paymentMode: offer.paymentMode
        )
    }

    /// 按等时长基准计算折扣百分比：同类日历周期（月与年、日与周）采用精确比例换算，跨类周期回退近似天数（R11 P2-5）。
    internal static func computeDiscountPercentage(
        originalPrice: Decimal,
        basePeriod: OfferPeriod,
        offerPrice: Decimal,
        offerPeriod: OfferPeriod,
        periodCount: Int,
        paymentMode: Product.SubscriptionOffer.PaymentMode
    ) -> Int {
        guard originalPrice > 0, offerPrice >= 0 else {
            return 0
        }
        let ratio = durationRatio(offerPeriod: offerPeriod, basePeriod: basePeriod)
        guard ratio > 0 else { return 0 }

        let normalizedOriginal: Decimal
        let normalizedOffer: Decimal
        switch paymentMode {
        case .freeTrial:
            return 100
        case .payUpFront:
            normalizedOriginal = originalPrice * ratio * Decimal(max(1, periodCount))
            normalizedOffer = offerPrice
        case .payAsYouGo:
            normalizedOriginal = originalPrice * ratio
            normalizedOffer = offerPrice
        default:
            normalizedOriginal = originalPrice
            normalizedOffer = offerPrice
        }

        guard normalizedOriginal > 0, normalizedOffer < normalizedOriginal else {
            return 0
        }
        if normalizedOffer == 0 {
            return 100
        }
        let discountDecimal = (normalizedOriginal - normalizedOffer) / normalizedOriginal * 100
        var rounded = Decimal()
        var mutableDiscount = discountDecimal
        NSDecimalRound(&rounded, &mutableDiscount, 0, .plain)
        return max(0, min(100, Int(truncating: rounded as NSDecimalNumber)))
    }

    private static func durationRatio(offerPeriod: OfferPeriod, basePeriod: OfferPeriod) -> Decimal {
        let offerCount = Decimal(max(1, offerPeriod.value))
        let baseCount = Decimal(max(1, basePeriod.value))
        // 同类日历周期（月与年，或日与周）精确换算，例如 6 个月对比 1 年为 0.5（R11 P2-5）。
        switch (offerPeriod.unit, basePeriod.unit) {
        case (.month, .month): return offerCount / baseCount
        case (.year, .year): return offerCount / baseCount
        case (.month, .year): return offerCount / (baseCount * 12)
        case (.year, .month): return (offerCount * 12) / baseCount
        case (.day, .day): return offerCount / baseCount
        case (.week, .week): return offerCount / baseCount
        case (.day, .week): return offerCount / (baseCount * 7)
        case (.week, .day): return (offerCount * 7) / baseCount
        default:
            let baseDays = approximateDays(for: basePeriod)
            let offerDays = approximateDays(for: offerPeriod)
            guard baseDays > 0, offerDays > 0 else { return 0 }
            return offerDays / baseDays
        }
    }

    private static func approximateDays(for period: OfferPeriod) -> Decimal {
        let count = Decimal(max(1, period.value))
        switch period.unit {
        case .day: return count
        case .week: return count * 7
        case .month: return count * 30
        case .year: return count * 365
        }
    }

    @MainActor public static func createOfferCode(code: String, discount: Int, type: OfferCode.OfferCodeType, partner: String?) -> OfferCode {
        return OfferCode(code: code, discount: discount, type: type, partner: partner)
    }
}
