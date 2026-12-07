//
//  SolanaTransactionOutcome.swift
//  WalletKit
//
//  Created by Andrey Yurkevich on 07.12.26.
//  Copyright © 2026 Reefr Wallet. All rights reserved.
//

import Foundation

/// Where a signed transaction stands on-chain, at `confirmed`.
public enum SolanaTransactionOutcome: Equatable, Sendable {
    /// Landed and failed: `error` is the RPC's `TransactionError` JSON,
    /// `logs` the program log lines.
    case failed(error: String, logs: [String])
    /// Not (yet) landed. `blockhashValid` is whether it still can.
    case notFound(blockhashValid: Bool)
    case succeeded
}

extension SolanaRPCClient {
    /// Looks `signature` up with `getTransaction`; if absent, checks
    /// `recentBlockhash` with `isBlockhashValid` to tell pending from expired.
    public func transactionOutcome(signature: String, recentBlockhash: Data) async throws -> SolanaTransactionOutcome {
        let config: [String: Any] = ["commitment": "confirmed", "encoding": "json", "maxSupportedTransactionVersion": 0]
        let params = try JSONSerialization.data(withJSONObject: [signature, config])
        let data = try await rpc.call(method: "getTransaction", params: params)

        guard
            let result = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) as? [String: Any],
            let meta = result["meta"] as? [String: Any]
        else {
            return .notFound(blockhashValid: try await isBlockhashValid(recentBlockhash))
        }

        let logs = meta["logMessages"] as? [String] ?? []
        guard let error = meta["err"], !(error is NSNull) else {
            return .succeeded
        }

        let errorData = try JSONSerialization.data(withJSONObject: error, options: [.fragmentsAllowed, .sortedKeys])
        return .failed(error: String(decoding: errorData, as: UTF8.self), logs: logs)
    }

    /// Whether `blockhash` can still be used — `isBlockhashValid` at `processed`.
    public func isBlockhashValid(_ blockhash: Data) async throws -> Bool {
        let params = BlockhashParams(blockhash: Base58.encode(blockhash))
        let response: SolanaRPCValue<Bool> = try await rpc.call(method: "isBlockhashValid", params: params)
        return response.value
    }

    private struct BlockhashParams: Encodable {
        let blockhash: String

        private struct Config: Encodable { let commitment = "processed" }

        func encode(to encoder: Encoder) throws {
            var container = encoder.unkeyedContainer()
            try container.encode(blockhash)
            try container.encode(Config())
        }
    }
}
