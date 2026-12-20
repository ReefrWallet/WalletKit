import BigInt
import Foundation
import Testing
@testable import WalletKit

private let environment = ProcessInfo.processInfo.environment

/// The suites that spend from `REEFR_TESTNET_MNEMONIC`'s accounts. They share wallets, `seqno`s and balances, so they
/// run one at a time.
@Suite(.serialized, .enabled(if: environment["REEFR_TESTNET_MNEMONIC"] != nil))
enum TonTestnet {
    /// Gram account 1 keeps for its own fees, Jetton returns included; the rest belongs to account 0.
    static let float = BigUInt(100_000_000)

    static func signer(_ index: UInt64) throws -> TonPKeySigner {
        let seed = try Mnemonic.fromPhrase(try #require(environment["REEFR_TESTNET_MNEMONIC"])).toSeed()
        let path = try DerivationPath(.ton(.testnet), accountIndex: index, curve: .ed25519)
        return try TonPKeySigner(
            network: .testnet,
            privateKey: seed.masterKey(curve: .ed25519).derive(path).privateKey(),
            derivationPath: path
        )
    }

    /// Sends account 0 what account 1 holds beyond ``float``, so Gram left there by earlier runs flows back.
    static func reclaim(client: TonClient) async throws {
        let (funder, holder) = (try signer(0), try signer(1))
        let (owner, address) = (try funder.address(), try holder.address())
        let balance = try await client.getNativeBalance(address)

        guard balance > float + TonTransactionBuilder.gramFeeReserve else {
            return
        }

        let ownerBefore = try await client.getNativeBalance(owner)
        let transfer = try await TonTransactionBuilder(client: client, publicKey: holder.account.publicKey.rawBytes)
            .buildTransfer(sender: address, recipient: owner, amount: balance - float, token: nil, options: [])

        _ = try await client.broadcast(transaction: transfer, signature: try await holder.sign(transaction: transfer))
        let deadline = ContinuousClock.now.advanced(by: .seconds(90))

        while try await client.getNativeBalance(owner) <= ownerBefore {
            guard ContinuousClock.now < deadline else {
                throw BlockchainClientError.transportError(reason: "account 0 was not credited in time")
            }

            try await Task.sleep(for: .seconds(3))
        }
    }
}
