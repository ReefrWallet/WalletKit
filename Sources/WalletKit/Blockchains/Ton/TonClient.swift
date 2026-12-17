//
//  TonClient.swift
//  WalletKit
//
//  Copyright © 2026 Reefr Wallet. All rights reserved.
//

import BigInt
import Foundation
import RequestPool

/// A TON account's lifecycle state.
public enum TonAccountState: Equatable, Sendable {
    case active
    case frozen
    /// No account exists on chain: no balance, never funded.
    case nonexistent
    /// Funded but not deployed: a first send must carry the wallet's `StateInit`.
    case uninitialized
}

/// What a TON message is expected to cost the sender, in nanograms.
public struct TonFeeEstimate: Equatable, Sendable {
    public let forwardFee: BigUInt
    public let gasFee: BigUInt
    public let inboundForwardFee: BigUInt
    public let storageFee: BigUInt

    public var total: BigUInt { forwardFee + gasFee + inboundForwardFee + storageFee }
}

/// TON client over the toncenter HTTP API: v2 for state and submission, v3 for history.
///
/// Gram is the only asset; Jettons arrive in a later milestone, so ``BlockchainClientFeature/allBalances``
/// is unsupported.
public struct TonClient: BlockchainClientProtocol, Sendable {
    public typealias Address = TonAddress

    public let network: TonNetwork
    let transport: any TonTransport

    public init(network: TonNetwork, apiKey: String? = nil, session: URLSession? = nil) {
        let trimmedKey = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.init(
            network: network,
            transport: TonCenterTransport(apiKey: trimmedKey?.isEmpty == false ? trimmedKey : nil, session: session)
        )
    }

    init(network: TonNetwork, transport: any TonTransport) {
        self.network = network
        self.transport = transport
    }

    // MARK: BlockchainClientProtocol

    public func makeAddress(_ string: String) throws -> TonAddress {
        let address = try TonAddress(string: string)
        try address.validate(for: network)
        return address
    }

    /// Gram under ``nativeTokenKey`` and every Jetton the indexer lists for `owner`, keyed by the master's
    /// address. The indexer only discovers holdings; it throws if any page fails, so a partial scan is never
    /// returned as complete.
    public func getAllBalances(_ owner: TonAddress) async throws -> [String: BigUInt] {
        var balances = [Self.nativeTokenKey: try await getNativeBalance(owner)]

        for wallet in try await indexedJettonWallets(owner: owner) {
            balances[wallet.master.string] = wallet.balance
        }

        return balances
    }

    public func getBalances(_ owner: TonAddress, tokens: [String]) async throws -> [String: BigUInt] {
        var balances: [String: BigUInt] = [:]

        for token in tokens {
            balances[token] = try await getBalance(owner, token: token)
        }

        return balances
    }

    /// Gram for ``nativeTokenKey``; otherwise the balance the owner's Jetton wallet reports itself.
    public func getBalance(_ owner: TonAddress, token: String) async throws -> BigUInt {
        guard token != Self.nativeTokenKey else {
            return try await getNativeBalance(owner)
        }

        return try await jettonBalance(owner: owner, master: try makeAddress(token))
    }

    public func getNativeBalance(_ owner: TonAddress) async throws -> BigUInt {
        try await accountInformation(owner).balance
    }

    public func getTokenInfo(_ token: String?) async throws -> TokenInfo {
        guard let token, token != Self.nativeTokenKey else {
            return .gram
        }

        return try await jettonInfo(master: try makeAddress(token))
    }

    /// Whether the wallet has ever been used: it exists (deployed, frozen or funded but undeployed), has a
    /// transaction, or owns a Jetton wallet. A deleted wallet has no state, so its indexed history is checked
    /// too. Use ``accountState(_:)`` for the current state.
    public func isActiveAccount(_ owner: TonAddress) async throws -> Bool {
        let information = try await accountInformation(owner)

        guard information.state == .nonexistent, information.lastTransactionLt == nil else {
            return true
        }

        guard try await !hasIndexedTransactions(owner) else {
            return true
        }

        return try await hasJettonWallets(owner: owner)
    }

    public func isSupported(_ feature: BlockchainClientFeature) -> Bool {
        switch feature {
        case .allBalances, .multipleBalances, .transactionHistory: true
        case .transactionSubscription: false
        }
    }

    /// Submits the signed external message for `transaction` (a ``TonUnsignedTransaction`` envelope) and
    /// returns its TEP-467 normalized hash, hex encoded.
    public func broadcast(transaction: Data, signature: Data) async throws(BroadcastError) -> String {
        let envelope = try preparingBroadcast {
            try JSONDecoder().decode(TonUnsignedTransaction.self, from: transaction)
        }

        return try await send(envelope, signature: signature)
    }

    public func identifier(transaction: Data, signature: Data) throws -> String {
        try JSONDecoder().decode(TonUnsignedTransaction.self, from: transaction).normalizedHash(signature: signature)
    }

    // MARK: Account

    public func accountState(_ owner: TonAddress) async throws -> TonAccountState {
        try await accountInformation(owner).state
    }

    /// The wallet's next `seqno`; `0` for an account that is not deployed.
    public func seqno(_ owner: TonAddress) async throws -> UInt32 {
        try await seqnoRead(owner, after: accountInformation(owner)).value
    }

    /// The `seqno` read after `information`, with the masterchain block and the account's latest transaction of the
    /// state it was read from (`nil` for an account that is not deployed, whose `0` comes from `information` itself).
    func seqnoRead(_ owner: TonAddress, after information: AccountInformation) async throws
        -> SeqnoRead {
        guard information.state == .active else {
            return SeqnoRead(value: 0)
        }

        let body = try JSONEncoder().encode(RunGetMethodRequest(address: owner.rawString, method: "seqno", stack: []))
        let result: RunGetMethodResult = try await post("runGetMethod", body: body)

        guard result.exitCode == 0, let entry = result.stack.first, entry.count == 2,
              case let .string(kind) = entry[0], kind == "num", case let .string(text) = entry[1],
              let value = UInt32(text.dropFirst(2), radix: 16)
        else {
            throw BlockchainClientError.decodingFailed(reason: "unexpected seqno result")
        }

        let lt = result.lastTransactionId.flatMap { UInt64($0.lt) }.flatMap { $0 == 0 ? nil : $0 }
        return SeqnoRead(value: value, block: result.blockId?.masterchainSeqno, lastTransactionLt: lt)
    }

    // MARK: Submission

    /// Submits `transaction` signed with `signature`; see ``broadcast(transaction:signature:)``.
    public func send(
        _ transaction: TonUnsignedTransaction,
        signature: Data
    ) async throws(BroadcastError) -> String {
        let (boc, hash) = try preparingBroadcast {
            (try transaction.signedMessage(signature: signature), try transaction.normalizedHash(signature: signature))
        }

        return try await submit(boc, normalizedHash: hash)
    }

    /// Submits an already signed message BoC, for resending a stored request. Returns `normalizedHash`.
    func submit(_ boc: Data, normalizedHash: String) async throws(BroadcastError) -> String {
        struct Accepted: Decodable {}

        let body = try preparingBroadcast { try JSONEncoder().encode(["boc": boc.base64EncodedString()]) }

        // toncenter documents that it blocks requests over its rate limit.
        let submission = Submission(
            identifier: normalizedHash,
            throttlingIsRefusal: true,
            translate: Self.translated
        )

        return try await submission.run { log in
            let url = network.rpcURL.appending(path: "sendBoc")
            let data = try await transport.submit(url, body: body, log: log)

            do {
                let _: Accepted = try Self.unwrap(data)
                return .accepted
            } catch let error as BlockchainClientError {
                // A server error, or a refusal without a code, says nothing about the message.
                guard case let .rpcError(code, _) = error, (1 ..< 500).contains(code) else {
                    throw error
                }

                return .rejected(error)
            }
        }
    }

    /// The expected fee of `transaction`, estimated on the actual message including a `StateInit` when the
    /// wallet is being deployed.
    public func estimateFee(_ transaction: TonUnsignedTransaction) async throws -> TonFeeEstimate {
        let wallet = try TonAddress(string: transaction.sender)
        let signedBody = try TonBOC.parse(transaction.body).appending(Data(repeating: 0, count: 64))

        var request = EstimateFeeRequest(
            address: wallet.rawString,
            body: TonBOC.serialize(signedBody).base64EncodedString(),
            ignoreChksig: true
        )

        if let stateInit = try transaction.stateInit.map(TonBOC.parse) {
            request.initCode = TonBOC.serialize(stateInit.refs[0]).base64EncodedString()
            request.initData = TonBOC.serialize(stateInit.refs[1]).base64EncodedString()
        }

        let result: EstimateFeeResult = try await post("estimateFee", body: JSONEncoder().encode(request))
        return TonFeeEstimate(
            forwardFee: BigUInt(result.sourceFees.forwardFee),
            gasFee: BigUInt(result.sourceFees.gasFee),
            inboundForwardFee: BigUInt(result.sourceFees.inboundForwardFee),
            storageFee: BigUInt(result.sourceFees.storageFee)
        )
    }
}

// MARK: - toncenter v2

extension TonClient {
    struct AccountInformation {
        let balance: BigUInt
        /// The logical time of the account's latest transaction; `nil` if it has none.
        var lastTransactionLt: UInt64?
        let state: TonAccountState
        /// Unix time of the chain state this was read from; `nil` if the node didn't say.
        var chainTime: UInt32?
        /// The masterchain block of that state; `nil` if the node didn't say.
        var masterchainBlock: UInt32?
    }

    struct Envelope<Result: Decodable>: Decodable {
        let ok: Bool
        let result: Result?
        let error: String?
        let code: Int?
    }

    struct EstimateFeeRequest: Encodable {
        let address: String
        let body: String
        let ignoreChksig: Bool
        var initCode: String?
        var initData: String?

        enum CodingKeys: String, CodingKey {
            case address, body
            case ignoreChksig = "ignore_chksig"
            case initCode = "init_code"
            case initData = "init_data"
        }
    }

    struct EstimateFeeResult: Decodable {
        struct Fees: Decodable {
            let forwardFee: UInt64
            let gasFee: UInt64
            let inboundForwardFee: UInt64
            let storageFee: UInt64

            enum CodingKeys: String, CodingKey {
                case forwardFee = "fwd_fee"
                case gasFee = "gas_fee"
                case inboundForwardFee = "in_fwd_fee"
                case storageFee = "storage_fee"
            }
        }

        let sourceFees: Fees

        enum CodingKeys: String, CodingKey {
            case sourceFees = "source_fees"
        }
    }

    struct RunGetMethodRequest: Codable {
        let address: String
        let method: String
        let stack: [[String]]
    }

    struct RunGetMethodResult: Decodable {
        let exitCode: Int
        let stack: [[JSONScalar]]
        /// The block whose state the getter ran against.
        let blockId: BlockId?
        /// The account's latest transaction in that state.
        let lastTransactionId: TransactionId?

        enum CodingKeys: String, CodingKey {
            case blockId = "block_id"
            case exitCode = "exit_code"
            case lastTransactionId = "last_transaction_id"
            case stack
        }
    }

    struct TransactionId: Decodable {
        let lt: String
    }

    /// A `seqno` with the state it was read from.
    struct SeqnoRead {
        let value: UInt32
        var block: UInt32?
        var lastTransactionLt: UInt64?
    }

    struct BlockId: Decodable {
        let seqno: UInt32
        let workchain: Int

        /// The block's `seqno` if it is a masterchain block, whose numbers are comparable across responses.
        var masterchainSeqno: UInt32? {
            workchain == -1 ? seqno : nil
        }
    }

    /// A stack entry component: a type tag or a value.
    enum JSONScalar: Decodable {
        /// A `cell` or `slice` entry: the BoC of its cell, base64.
        case bytes(String)
        case other
        case string(String)

        init(from decoder: any Decoder) throws {
            struct Cell: Decodable {
                let bytes: String
            }

            if let text = try? decoder.singleValueContainer().decode(String.self) {
                self = .string(text)
            } else if let cell = try? Cell(from: decoder) {
                self = .bytes(cell.bytes)
            } else {
                self = .other
            }
        }
    }

    func accountInformation(_ owner: TonAddress) async throws -> AccountInformation {
        struct Result: Decodable {
            let balance: String
            let lastTransactionId: TransactionId?
            let state: String
            let syncUtime: UInt32?
            let blockId: BlockId?

            enum CodingKeys: String, CodingKey {
                case balance
                case blockId = "block_id"
                case lastTransactionId = "last_transaction_id"
                case state
                case syncUtime = "sync_utime"
            }
        }

        let result: Result = try await get("getAddressInformation", query: ["address": owner.rawString])

        guard let balance = BigUInt(result.balance) else {
            throw BlockchainClientError.decodingFailed(reason: "invalid TON balance \(result.balance)")
        }

        let lt = result.lastTransactionId.flatMap { UInt64($0.lt) }.flatMap { $0 == 0 ? nil : $0 }

        func information(_ state: TonAccountState) -> AccountInformation {
            AccountInformation(
                balance: balance,
                lastTransactionLt: lt,
                state: state,
                chainTime: result.syncUtime,
                masterchainBlock: result.blockId?.masterchainSeqno
            )
        }

        switch result.state {
        case "active": return information(.active)
        case "frozen": return information(.frozen)
        case "uninitialized": return information(balance == 0 ? .nonexistent : .uninitialized)
        default: throw BlockchainClientError.decodingFailed(reason: "unknown TON account state \(result.state)")
        }
    }

    /// Query items with every reserved character escaped. Hashes and cursors are base64, and a bare `+` reaches
    /// the server as a space, which it rejects.
    static func queryItems(_ query: [String: String]) -> [URLQueryItem] {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

        return query.sorted { $0.key < $1.key }.map {
            URLQueryItem(name: $0.key, value: $0.value.addingPercentEncoding(withAllowedCharacters: allowed))
        }
    }

    func get<Result: Decodable>(_ method: String, query: [String: String]) async throws -> Result {
        var components = URLComponents(url: network.rpcURL.appending(path: method), resolvingAgainstBaseURL: false)
        components?.percentEncodedQueryItems = Self.queryItems(query)

        guard let url = components?.url else {
            throw BlockchainClientError.invalidResponse(reason: "invalid toncenter URL")
        }

        return try Self.unwrap(try await transport.get(url))
    }

    func post<Result: Decodable>(_ method: String, body: Data) async throws -> Result {
        try Self.unwrap(try await postData(method, body: body))
    }

    func postData(_ method: String, body: Data) async throws -> Data {
        try await transport.post(network.rpcURL.appending(path: method), body: body)
    }

    private static func unwrap<Result: Decodable>(_ data: Data) throws -> Result {
        let envelope: Envelope<Result>

        do {
            envelope = try JSONDecoder().decode(Envelope<Result>.self, from: data)
        } catch {
            throw BlockchainClientError.decodingFailed(reason: "toncenter: \(error)")
        }

        guard envelope.ok, let result = envelope.result else {
            let code = envelope.code ?? 0
            let message = envelope.error ?? "unknown error"

            if code == 429 {
                throw BlockchainClientError.quotaExceeded(code: code, message: message, retryAfter: nil)
            }

            throw BlockchainClientError.rpcError(code: code, message: message)
        }

        return result
    }
}
