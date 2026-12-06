//
//  TronRawTransaction.swift
//  WalletKit
//
//  Created by Andrey Yurkevich on 13/10/2026.
//  Copyright © 2026 Reefr Wallet. All rights reserved.
//

import CryptoKit
import Foundation
import WalletKitRust

/// A fail-closed decoder for a Tron `Transaction.raw` protobuf — the
/// `raw_data_hex` bytes a Tron signature covers (`sha256(raw) == txID`).
///
/// Accepts exactly one `TransferContract`, `TriggerSmartContract` or
/// Stake 2.0 (`FreezeBalanceV2Contract`, `UnfreezeBalanceV2Contract`,
/// `WithdrawExpireUnfreezeContract`, `CancelAllUnfreezeV2Contract`),
/// `VoteWitnessContract` or `WithdrawBalanceContract` with the default permission. Rejects
/// every other contract type, multi-sig permission ids, `auths`/`scripts`,
/// TRC-10 call values, unknown or repeated fields, wire-type mismatches,
/// negative `int64`s and trailing bytes, so what is previewed is exactly
/// what gets signed.
public struct TronRawTransaction: Equatable, Sendable {
    /// The resource a Stake 2.0 freeze/unfreeze applies to
    /// (`protocol.ResourceCode`).
    public enum Resource: UInt64, Codable, Equatable, Sendable {
        case bandwidth = 0
        case energy = 1
        case tronPower = 2

        var name: String {
            switch self {
            case .bandwidth: "BANDWIDTH"
            case .energy: "ENERGY"
            case .tronPower: "TRON_POWER"
            }
        }
    }

    /// One representative's share of a vote.
    public struct Vote: Codable, Equatable, Sendable {
        public let address: TronAddress
        public let count: UInt64

        public init(address: TronAddress, count: UInt64) {
            self.address = address
            self.count = count
        }
    }

    public enum Contract: Equatable, Sendable {
        case transfer(owner: TronAddress, to: TronAddress, amount: UInt64)
        case triggerSmartContract(owner: TronAddress, contract: TronAddress, callValue: UInt64, data: Data)
        /// Stake 2.0 stake: freezes `amount` SUN for `resource`.
        case freezeBalanceV2(owner: TronAddress, amount: UInt64, resource: Resource)
        /// Stake 2.0 unstake: starts unfreezing `amount` SUN of `resource`.
        case unfreezeBalanceV2(owner: TronAddress, amount: UInt64, resource: Resource)
        /// Stake 2.0: withdraws unstaked TRX whose waiting period has ended.
        case withdrawExpireUnfreeze(owner: TronAddress)
        /// Stake 2.0: cancels every pending unstake, returning it to the stake.
        case cancelAllUnfreezeV2(owner: TronAddress)
        /// Replaces the owner's votes with `votes` (representative, count).
        case voteWitness(owner: TronAddress, votes: [Vote])
        /// Claims the owner's voting rewards.
        case withdrawBalance(owner: TronAddress)

        public var owner: TronAddress {
            switch self {
            case let .transfer(owner, _, _),
                 let .triggerSmartContract(owner, _, _, _),
                 let .freezeBalanceV2(owner, _, _),
                 let .unfreezeBalanceV2(owner, _, _),
                 let .withdrawExpireUnfreeze(owner),
                 let .cancelAllUnfreezeV2(owner),
                 let .voteWitness(owner, _),
                 let .withdrawBalance(owner):
                owner
            }
        }
    }

    public let contract: Contract
    /// Milliseconds since the epoch.
    public let expiration: UInt64
    /// Energy cost cap in SUN (`TriggerSmartContract` only, in practice).
    public let feeLimit: UInt64?
    /// The optional `data` memo.
    public let memo: Data?
    /// The exact bytes that get signed.
    public let rawBytes: Data
    public let refBlockBytes: Data
    public let refBlockHash: Data
    public let refBlockNum: UInt64?
    /// Milliseconds since the epoch.
    public let timestamp: UInt64?

    /// `sha256(rawBytes)` — the transaction id.
    public var txId: Data {
        Data(SHA256.hash(data: rawBytes))
    }

    /// Decodes `rawBytes`, throwing ``BlockchainClientError/decodingFailed(reason:)``
    /// for anything outside the supported subset.
    public init(rawBytes: Data) throws {
        let fields = try ProtoFields(rawBytes, allowed: [
            1: .bytes, 3: .varint, 4: .bytes, 8: .varint, 10: .bytes, 11: .bytes, 14: .varint, 18: .varint
        ])

        let refBlockBytes = try fields.requiredBytes(1)
        let refBlockHash = try fields.requiredBytes(4)
        guard refBlockBytes.count == 2, refBlockHash.count == 8 else {
            throw Self.invalid("unexpected reference block length")
        }

        self.rawBytes = rawBytes
        self.refBlockBytes = refBlockBytes
        self.refBlockHash = refBlockHash
        refBlockNum = try fields.optionalInt64(3)
        expiration = try fields.requiredInt64(8)
        memo = fields.optionalBytes(10)
        contract = try Self.decodeContract(try fields.requiredBytes(11))
        timestamp = try fields.optionalInt64(14)
        feeLimit = try fields.optionalInt64(18)
    }

    /// Decodes the `raw_data_hex` of a TronGrid-shaped `{txID, raw_data, raw_data_hex}` JSON,
    /// e.g. what ``TronClient/buildStakingTransaction(_:)`` returns.
    public init(envelope: Data) throws {
        guard
            let json = try JSONSerialization.jsonObject(with: envelope) as? [String: Any],
            let hex = json["raw_data_hex"] as? String
        else {
            throw Self.invalid("missing raw_data_hex")
        }

        try self.init(rawBytes: Data(hexString: hex))
    }

    /// The TronGrid-shaped `{txID, raw_data, raw_data_hex}` JSON both
    /// ``TronPKeySigner`` and ``TronTrezorSigner`` accept, built from the
    /// decoded fields rather than any dapp-supplied JSON.
    public func signingEnvelope() throws -> Data {
        var rawData: [String: Any] = [
            "contract": [contractJSON],
            "expiration": expiration,
            "ref_block_bytes": refBlockBytes.bareHex,
            "ref_block_hash": refBlockHash.bareHex,
            "timestamp": timestamp ?? 0
        ]

        if let feeLimit {
            rawData["fee_limit"] = feeLimit
        }

        if let memo {
            rawData["data"] = memo.bareHex
        }

        if let refBlockNum {
            rawData["ref_block_num"] = refBlockNum
        }

        return try JSONSerialization.data(
            withJSONObject: ["raw_data": rawData, "raw_data_hex": rawBytes.bareHex, "txID": txId.bareHex],
            options: [.sortedKeys]
        )
    }

    /// Whether ``TronTrezorSigner`` would sign exactly ``rawBytes``: Trezor
    /// signs its own re-serialization of the envelope's fields, which
    /// drops anything it doesn't model.
    public var isTrezorReproducible: Bool {
        guard
            let envelope = try? signingEnvelope(),
            let json = String(bytes: envelope, encoding: .utf8)
        else {
            return false
        }

        return (try? tronRawData(transaction: json)) == rawBytes
    }

    /// This transaction with `memo` as its note, re-encoded field by field. Throws unless the result decodes to
    /// the same contract with that memo.
    public func adding(memo: Data) throws -> TronRawTransaction {
        guard
            var envelope = try JSONSerialization.jsonObject(with: signingEnvelope()) as? [String: Any],
            var rawData = envelope["raw_data"] as? [String: Any]
        else {
            throw Self.invalid("unexpected signing envelope")
        }

        rawData["data"] = memo.bareHex
        envelope["raw_data"] = rawData

        guard let json = String(bytes: try JSONSerialization.data(withJSONObject: envelope), encoding: .utf8) else {
            throw Self.invalid("unexpected signing envelope")
        }

        let transaction = try TronRawTransaction(rawBytes: try tronRawData(transaction: json))

        guard
            transaction.contract == contract,
            transaction.expiration == expiration,
            transaction.feeLimit == feeLimit,
            transaction.memo == memo,
            transaction.refBlockBytes == refBlockBytes,
            transaction.refBlockHash == refBlockHash
        else {
            throw Self.invalid("memo re-encoding changed the transaction")
        }

        return transaction
    }

    private var contractJSON: [String: Any] {
        switch contract {
        case let .transfer(owner, to, amount):
            return [
                "parameter": [
                    "type_url": Self.transferTypeURL,
                    "value": [
                        "amount": amount,
                        "owner_address": owner.rawBytes.bareHex,
                        "to_address": to.rawBytes.bareHex
                    ]
                ],
                "type": "TransferContract"
            ]
        case let .triggerSmartContract(owner, contract, callValue, data):
            var value: [String: Any] = [
                "contract_address": contract.rawBytes.bareHex,
                "data": data.bareHex,
                "owner_address": owner.rawBytes.bareHex
            ]

            if callValue > 0 {
                value["call_value"] = callValue
            }

            return ["parameter": ["type_url": Self.triggerTypeURL, "value": value], "type": "TriggerSmartContract"]
        case let .freezeBalanceV2(owner, amount, resource):
            return Self.stakeJSON(
                "FreezeBalanceV2Contract",
                owner: owner,
                amount: ("frozen_balance", amount),
                resource: resource
            )

        case let .unfreezeBalanceV2(owner, amount, resource):
            return Self.stakeJSON(
                "UnfreezeBalanceV2Contract",
                owner: owner,
                amount: ("unfreeze_balance", amount),
                resource: resource
            )

        case let .withdrawExpireUnfreeze(owner):
            return Self.stakeJSON("WithdrawExpireUnfreezeContract", owner: owner)
        case let .cancelAllUnfreezeV2(owner):
            return Self.stakeJSON("CancelAllUnfreezeV2Contract", owner: owner)
        case let .withdrawBalance(owner):
            return Self.stakeJSON("WithdrawBalanceContract", owner: owner)
        case let .voteWitness(owner, votes):
            var value: [String: Any] = ["owner_address": owner.rawBytes.bareHex]

            if !votes.isEmpty {
                value["votes"] = votes.map { ["vote_address": $0.address.rawBytes.bareHex, "vote_count": $0.count] }
            }

            let type = "VoteWitnessContract"
            return ["parameter": ["type_url": Self.typeURL(type), "value": value], "type": type]
        }
    }

    /// TronGrid JSON for the Stake 2.0 contracts; zero/default fields are
    /// omitted, as protobuf does.
    private static func stakeJSON(
        _ type: String,
        owner: TronAddress,
        amount: (key: String, value: UInt64)? = nil,
        resource: Resource = .bandwidth
    ) -> [String: Any] {
        var value: [String: Any] = ["owner_address": owner.rawBytes.bareHex]

        if let amount, amount.value > 0 {
            value[amount.key] = amount.value
        }

        if resource != .bandwidth {
            value["resource"] = resource.name
        }

        return ["parameter": ["type_url": typeURL(type), "value": value], "type": type]
    }
}

// MARK: - Contract decoding

private extension TronRawTransaction {
    struct Stake {
        let amount: UInt64
        let owner: TronAddress
        let resource: Resource
    }

    static let transferTypeURL = typeURL("TransferContract")
    static let triggerTypeURL = typeURL("TriggerSmartContract")
    static let freezeV2TypeURL = typeURL("FreezeBalanceV2Contract")
    static let unfreezeV2TypeURL = typeURL("UnfreezeBalanceV2Contract")
    static let withdrawExpireUnfreezeTypeURL = typeURL("WithdrawExpireUnfreezeContract")
    static let cancelAllUnfreezeV2TypeURL = typeURL("CancelAllUnfreezeV2Contract")
    static let voteWitnessTypeURL = typeURL("VoteWitnessContract")
    static let withdrawBalanceTypeURL = typeURL("WithdrawBalanceContract")

    static func typeURL(_ type: String) -> String {
        "type.googleapis.com/protocol.\(type)"
    }

    static func decodeContract(_ bytes: Data) throws -> Contract {
        let fields = try ProtoFields(bytes, allowed: [1: .varint, 2: .bytes, 5: .varint])

        guard try fields.optionalInt64(5) ?? 0 == 0 else {
            throw invalid("only the owner permission is supported")
        }

        let type = try fields.requiredInt64(1)
        let any = try ProtoFields(try fields.requiredBytes(2), allowed: [1: .bytes, 2: .bytes])
        let typeURL = String(data: try any.requiredBytes(1), encoding: .utf8)
        let value = any.optionalBytes(2) ?? Data()

        switch (type, typeURL) {
        case (1, transferTypeURL):
            return try decodeTransfer(value)
        case (4, voteWitnessTypeURL):
            return try decodeVote(value)
        case (13, withdrawBalanceTypeURL):
            return .withdrawBalance(owner: try ownerOnly(value))
        case (59, cancelAllUnfreezeV2TypeURL):
            return .cancelAllUnfreezeV2(owner: try ownerOnly(value))
        case (31, triggerTypeURL):
            return try decodeTrigger(value)
        case (54, freezeV2TypeURL):
            let stake = try decodeStake(value)
            return .freezeBalanceV2(owner: stake.owner, amount: stake.amount, resource: stake.resource)
        case (55, unfreezeV2TypeURL):
            let stake = try decodeStake(value)
            return .unfreezeBalanceV2(owner: stake.owner, amount: stake.amount, resource: stake.resource)
        case (56, withdrawExpireUnfreezeTypeURL):
            return .withdrawExpireUnfreeze(owner: try ownerOnly(value))
        default:
            throw invalid("unsupported contract type \(type)")
        }
    }

    /// `FreezeBalanceV2Contract` / `UnfreezeBalanceV2Contract`: owner (1),
    /// amount in SUN (2), `ResourceCode` (3, default `BANDWIDTH`).
    static func decodeStake(_ bytes: Data) throws -> Stake {
        let fields = try ProtoFields(bytes, allowed: [1: .bytes, 2: .varint, 3: .varint])

        guard let resource = Resource(rawValue: try fields.optionalInt64(3) ?? 0) else {
            throw invalid("unsupported staking resource")
        }

        return Stake(
            amount: try fields.optionalInt64(2) ?? 0,
            owner: try address(fields.requiredBytes(1)),
            resource: resource
        )
    }

    /// A contract whose only field is the owner (1).
    static func ownerOnly(_ bytes: Data) throws -> TronAddress {
        try address(ProtoFields(bytes, allowed: [1: .bytes]).requiredBytes(1))
    }

    /// `VoteWitnessContract`: owner (1) and repeated `Vote` (2) of
    /// representative address (1) and count (2). The deprecated `support`
    /// field (3) is rejected.
    static func decodeVote(_ bytes: Data) throws -> Contract {
        let fields = try ProtoFields(bytes, allowed: [1: .bytes, 2: .bytes], repeatable: [2])
        let votes = try fields.repeatedBytes(2).map { entry in
            let vote = try ProtoFields(entry, allowed: [1: .bytes, 2: .varint])
            return Vote(address: try address(vote.requiredBytes(1)), count: try vote.optionalInt64(2) ?? 0)
        }

        return .voteWitness(owner: try address(fields.requiredBytes(1)), votes: votes)
    }

    static func decodeTransfer(_ bytes: Data) throws -> Contract {
        let fields = try ProtoFields(bytes, allowed: [1: .bytes, 2: .bytes, 3: .varint])
        return .transfer(
            owner: try address(fields.requiredBytes(1)),
            to: try address(fields.requiredBytes(2)),
            amount: try fields.optionalInt64(3) ?? 0
        )
    }

    static func decodeTrigger(_ bytes: Data) throws -> Contract {
        let fields = try ProtoFields(
            bytes,
            allowed: [1: .bytes, 2: .bytes, 3: .varint, 4: .bytes, 5: .varint, 6: .varint]
        )

        guard try fields.optionalInt64(5) ?? 0 == 0, try fields.optionalInt64(6) ?? 0 == 0 else {
            throw invalid("TRC-10 call values are not supported")
        }

        return .triggerSmartContract(
            owner: try address(fields.requiredBytes(1)),
            contract: try address(fields.requiredBytes(2)),
            callValue: try fields.optionalInt64(3) ?? 0,
            data: fields.optionalBytes(4) ?? Data()
        )
    }

    static func address(_ bytes: Data) throws -> TronAddress {
        do {
            return try TronAddress(rawBytes: bytes)
        } catch {
            throw invalid("invalid address")
        }
    }

    static func invalid(_ reason: String) -> BlockchainClientError {
        .decodingFailed(reason: "Tron transaction: \(reason)")
    }
}

// MARK: - Protobuf reader

/// One message's fields, read strictly: every field must be in `allowed`
/// with its declared wire type and appear at most once, except the
/// length-delimited fields in `repeatable`.
private struct ProtoFields {
    enum WireType: UInt64 {
        case varint = 0
        case bytes = 2
    }

    private var bytes: [UInt64: Data] = [:]
    private var repeated: [UInt64: [Data]] = [:]
    private var varints: [UInt64: UInt64] = [:]

    init(_ data: Data, allowed: [UInt64: WireType], repeatable: Set<UInt64> = []) throws {
        var reader = ProtoReader(data: data)

        while !reader.isAtEnd {
            let key = try reader.varint()
            let number = key >> 3

            guard
                let wireType = WireType(rawValue: key & 0x7),
                allowed[number] == wireType,
                repeatable.contains(number) && wireType == .bytes || (bytes[number] == nil && varints[number] == nil)
            else {
                throw TronRawTransaction.invalidField(number)
            }

            switch wireType {
            case .varint:
                varints[number] = try reader.varint()
            case .bytes:
                let value = try reader.lengthDelimited()

                if repeatable.contains(number) {
                    repeated[number, default: []].append(value)
                } else {
                    bytes[number] = value
                }
            }
        }
    }

    func repeatedBytes(_ number: UInt64) -> [Data] {
        repeated[number] ?? []
    }

    func optionalBytes(_ number: UInt64) -> Data? {
        bytes[number]
    }

    func requiredBytes(_ number: UInt64) throws -> Data {
        guard let value = bytes[number] else {
            throw TronRawTransaction.invalidField(number)
        }

        return value
    }

    /// A non-negative protobuf `int64`.
    func optionalInt64(_ number: UInt64) throws -> UInt64? {
        guard let value = varints[number] else {
            return nil
        }

        guard value <= UInt64(Int64.max) else {
            throw TronRawTransaction.invalidField(number)
        }

        return value
    }

    func requiredInt64(_ number: UInt64) throws -> UInt64 {
        guard let value = try optionalInt64(number) else {
            throw TronRawTransaction.invalidField(number)
        }

        return value
    }
}

private struct ProtoReader {
    let data: Data
    private var offset: Data.Index

    init(data: Data) {
        self.data = data
        offset = data.startIndex
    }

    var isAtEnd: Bool {
        offset == data.endIndex
    }

    mutating func varint() throws -> UInt64 {
        var value: UInt64 = 0

        for shift in stride(from: UInt64(0), to: 70, by: 7) {
            guard offset < data.endIndex else {
                throw TronRawTransaction.truncated
            }

            let byte = data[offset]
            offset += 1

            guard shift < 63 || byte <= 1 else {
                throw TronRawTransaction.truncated
            }

            value |= UInt64(byte & 0x7f) << shift

            if byte & 0x80 == 0 {
                return value
            }
        }

        throw TronRawTransaction.truncated
    }

    mutating func lengthDelimited() throws -> Data {
        let length = try varint()

        guard length <= UInt64(data.endIndex - offset) else {
            throw TronRawTransaction.truncated
        }

        let end = offset + Int(length)
        defer { offset = end }

        return Data(data[offset..<end])
    }
}

private extension TronRawTransaction {
    static var truncated: BlockchainClientError {
        invalid("malformed protobuf")
    }

    static func invalidField(_ number: UInt64) -> BlockchainClientError {
        invalid("unexpected, repeated or missing field \(number)")
    }
}

extension Data {
    /// Lowercase hex without a `0x` prefix, as TronGrid uses.
    var bareHex: String {
        map { String(format: "%02x", $0) }.joined()
    }
} // swiftlint:disable:this file_length
