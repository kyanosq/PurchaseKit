import Foundation
import StoreKit

/// The verified fields consumed by the delivery/refresh commit. No public construction or authorization API.
@available(iOS 17.0, macOS 14.0, watchOS 10.0, tvOS 17.0, *)
struct EntitlementTransaction: Sendable {
    let productID: String
    let productType: Product.ProductType
    var id: UInt64? = nil
    var originalID: UInt64? = nil
    var purchaseDate: Date? = nil
    var signedDate: Date? = nil
    var expirationDate: Date? = nil
    var revocationDate: Date? = nil
    var isUpgraded = false
    var isTrial = false
    var ownershipType: Transaction.OwnershipType? = nil
    var price: Decimal? = nil
    var transaction: Transaction? = nil
}

@available(iOS 17.0, macOS 14.0, watchOS 10.0, tvOS 17.0, *)
extension VerificationResult where SignedType == Transaction {
    func mapEntitlement() -> Result<EntitlementTransaction, Error> {
        func fields(_ transaction: Transaction) -> EntitlementTransaction {
            let isTrial: Bool
            if #available(iOS 17.2, macOS 14.2, tvOS 17.2, watchOS 10.2, *) {
                if let offer = transaction.offer {
                    isTrial = offer.type == .introductory && offer.paymentMode == .freeTrial
                } else {
                    isTrial = false
                }
            } else {
                isTrial = transaction.offerType == .introductory
            }
            return EntitlementTransaction(
                productID: transaction.productID,
                productType: transaction.productType,
                id: transaction.id,
                originalID: transaction.originalID,
                purchaseDate: transaction.purchaseDate,
                signedDate: transaction.signedDate,
                expirationDate: transaction.expirationDate,
                revocationDate: transaction.revocationDate,
                isUpgraded: transaction.isUpgraded,
                isTrial: isTrial,
                ownershipType: transaction.ownershipType,
                price: transaction.price,
                transaction: transaction
            )
        }
        switch self {
        case .verified(let transaction): return .success(fields(transaction))
        case .unverified: return .failure(StoreError.failedVerification)
        }
    }
}
