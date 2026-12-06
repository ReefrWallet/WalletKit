import BigInt
import Foundation

public struct TronTransactionBuilder: BlockchainTransactionBuilderProtocol {
    public typealias Address = TronAddress

    private let client: TronClient

    public init(client: TronClient) {
        self.client = client
    }

    public func buildTransfer(
        sender: TronAddress,
        recipient: TronAddress,
        amount: BigUInt,
        token: String?,
        options: [BlockchainTransactionBuilderOptions]
    ) async throws -> Data {
        var callData: Data?
        var feeLimit: UInt64?
        var memo: Data?

        for option in options {
            switch option {
            case let .tronCallData(value):
                callData = value
            case let .tronFeeLimit(value):
                feeLimit = value
            case let .tronMemo(value):
                memo = value
            default:
                break
            }
        }

        return try await client.buildTransfer(
            sender: sender,
            recipient: recipient,
            amount: amount,
            token: token,
            feeLimit: feeLimit,
            callData: callData,
            memo: memo
        )
    }
}
