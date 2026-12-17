//
//  EsploraClient.swift
//  WalletKit
//

import Foundation
import RequestPool

/// A client for an Esplora-compatible REST API (blockstream.info,
/// mempool.space, self-hosted `electrs --http-addr`, ...).
///
/// Pacing and retries come from the shared request pool. The public default
/// (blockstream.info) and a self-hosted instance are different origins and
/// don't throttle each other.
struct EsploraClient: Sendable {
    let endpoint: URL
    /// `nil` for the request pool's own.
    var session: URLSession?

    struct AddressStats: Decodable {
        struct Stats: Decodable {
            let fundedTxoSum: UInt64
            let spentTxoSum: UInt64

            enum CodingKeys: String, CodingKey {
                case fundedTxoSum = "funded_txo_sum"
                case spentTxoSum = "spent_txo_sum"
            }
        }

        let chainStats: Stats
        let mempoolStats: Stats

        enum CodingKeys: String, CodingKey {
            case chainStats = "chain_stats"
            case mempoolStats = "mempool_stats"
        }
    }

    struct TxOut: Decodable {
        let scriptpubkey: String
        let value: UInt64
    }

    struct Vin: Decodable {
        let prevout: TxOut?
    }

    struct TxStatus: Decodable {
        let confirmed: Bool
        let blockHeight: UInt64?
        let blockTime: UInt64?

        enum CodingKeys: String, CodingKey {
            case confirmed
            case blockHeight = "block_height"
            case blockTime = "block_time"
        }
    }

    struct Transaction: Decodable {
        let txid: String
        let vin: [Vin]
        let vout: [TxOut]
        let status: TxStatus
    }

    struct Utxo: Decodable {
        let txid: String
        let vout: UInt32
        let value: UInt64
        let status: TxStatus
    }

    /// `GET /address/:address` — confirmed and mempool funded/spent sums.
    func addressStats(_ address: String) async throws -> AddressStats {
        try await get("address/\(address)")
    }

    /// `GET /address/:address/txs` — the first page: unconfirmed plus the
    /// most recent 25 confirmed transactions, newest first.
    func addressTransactions(_ address: String) async throws -> [Transaction] {
        try await get("address/\(address)/txs")
    }

    /// `GET /address/:address/txs/chain/:lastSeenTxid` — the next page of
    /// confirmed transactions after `lastSeenTxid`, 25 at a time, newest
    /// first. Esplora only paginates confirmed history this way; the
    /// first page (``addressTransactions``) already includes everything
    /// unconfirmed.
    func addressTransactions(_ address: String, after lastSeenTxid: String) async throws -> [Transaction] {
        try await get("address/\(address)/txs/chain/\(lastSeenTxid)")
    }

    /// `GET /address/:address/utxo`.
    func addressUtxos(_ address: String) async throws -> [Utxo] {
        try await get("address/\(address)/utxo")
    }

    /// `GET /tx/:txid`.
    func transaction(_ txid: String) async throws -> Transaction {
        try await get("tx/\(txid)")
    }

    /// `GET /tx/:txid/hex` — the raw consensus-serialized transaction,
    /// hex-encoded plain text (not JSON).
    func rawTransaction(_ txid: String) async throws -> Data {
        let data = try await requestData("tx/\(txid)/hex")
        guard let hex = String(data: data, encoding: .utf8) else {
            throw BlockchainClientError.decodingFailed(reason: "raw transaction response is not UTF-8 text")
        }

        return try Data(hexString: hex.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// `GET /fee-estimates` — a `{"1": 87.882, "2": 45.2, ...}` map from
    /// confirmation-target block count to fee rate in sat/vB.
    func feeEstimates() async throws -> [String: Double] {
        try await get("fee-estimates")
    }

    /// `GET /blocks/tip/height` — the current chain tip height, plain
    /// text (not JSON).
    func tipHeight() async throws -> UInt64 {
        let data = try await requestData("blocks/tip/height")
        guard let text = String(data: data, encoding: .utf8),
              let height = UInt64(text.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw BlockchainClientError.decodingFailed(reason: "malformed /blocks/tip/height response")
        }

        return height
    }

    /// `POST /tx` — broadcasts `rawTransactionHex` (lowercase hex), whose txid is `identifier`.
    func submit(
        rawTransactionHex: String,
        identifier: String,
        log: AttemptLog
    ) async throws -> Submission.Verdict {
        var request = URLRequest(url: endpoint.appending(path: "tx"))
        request.httpBody = Data(rawTransactionHex.utf8)
        request.httpMethod = "POST"

        do {
            let reply = try await RequestChannel.ambient.send(
                request,
                to: KnownEndpoints.rest(endpoint),
                replay: .submission,
                session: session,
                log: log
            )

            return try .acknowledged(String(data: reply.data, encoding: .utf8), as: identifier)
        } catch let TransportError.status(reply) where BitcoinClient.isDuplicate(reply.excerpt) {
            // The server has it from an earlier broadcast.
            return .accepted
        }
    }

    // MARK: - Private helpers

    private func get<T: Decodable>(_ path: String) async throws -> T {
        let data = try await requestData(path)

        do {
            // Every snake_case JSON field already has an explicit
            // `CodingKeys` mapping below — no `keyDecodingStrategy`
            // needed (and combining one with explicit raw string keys
            // would double-transform and fail to match).
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw BlockchainClientError.decodingFailed(reason: "\(error)")
        }
    }

    private func requestData(_ path: String) async throws -> Data {
        try await translatingErrors {
            try await RequestChannel.ambient.send(
                URLRequest(url: endpoint.appending(path: path)),
                to: KnownEndpoints.rest(endpoint),
                session: session
            ).data
        }
    }
}
