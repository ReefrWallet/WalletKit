//
//  SuiGRPCClient.swift
//  WalletKit
//
//  Created by Andrey Yurkevich on 17/08/2026.
//  Copyright © 2026 Reefr Wallet. All rights reserved.
//

import BigInt
import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2Posix
import RequestPool
import SwiftProtobuf
import WalletKitGRPC

/// A client for Sui's gRPC full-node API.
public struct SuiGRPCClient: Sendable {
    private let host: String
    private let port: Int
    private let useTLS: Bool
    private let rpcTimeout: Int

    /// Creates a client for the gRPC full node at `host`.
    ///
    /// - Parameters:
    ///   - host: The full node's hostname (or IP address).
    ///   - port: The gRPC port. Defaults to `443`.
    ///   - useTLS: Whether to use TLS. Defaults to `true`.
    ///   - rpcTimeout: The deadline applied to every RPC, in seconds.
    public init(host: String, port: Int = 443, useTLS: Bool = true, rpcTimeout: Int = 10) {
        self.host = host
        self.port = port
        self.useTLS = useTLS
        self.rpcTimeout = rpcTimeout
    }

    var callOptions: GRPCCore.CallOptions {
        var options = GRPCCore.CallOptions.defaults
        options.timeout = .seconds(rpcTimeout)
        return options
    }

    /// Reads `address`'s balance of `coinType` — any Sui coin, not just
    /// native SUI.
    ///
    /// - Parameters:
    ///   - address: The account to read the balance of.
    ///   - coinType: The coin type, e.g. `"0x2::sui::SUI"`.
    /// - Returns: The balance, in the coin's smallest unit.
    /// - Throws: ``BlockchainClientError`` on a transport, RPC, or
    ///   decoding failure.
    public func coinBalance(of address: SuiAddress, coinType: String = "0x2::sui::SUI") async throws -> UInt64 {
        try await withStateServiceClient { client in
            let request = Sui_Rpc_V2_GetBalanceRequest.with {
                $0.owner = address.string
                $0.coinType = coinType
            }

            let response = try await rpc {
                try await client.getBalance(
                    request: ClientRequest(message: request),
                    options: self.callOptions
                )
            }

            return response.balance.balance
        }
    }

    public func listAllBalances(of address: SuiAddress) async throws -> [Sui_Rpc_V2_Balance] {
        try await withStateServiceClient { client in
            let request = Sui_Rpc_V2_ListBalancesRequest.with {
                $0.owner = address.string
            }

            let response = try await rpc {
                try await client.listBalances(
                    request: ClientRequest(message: request),
                    options: self.callOptions
                )
            }

            return response.balances
        }
    }

    /// Reads `coinType`'s metadata — name, symbol, and decimals.
    ///
    /// - Parameter coinType: The coin type, e.g. `"0x2::sui::SUI"`.
    /// - Returns: The coin's metadata.
    /// - Throws: ``BlockchainClientError`` on a transport, RPC, or
    ///   decoding failure.
    public func coinInfo(coinType: String = "0x2::sui::SUI") async throws -> TokenInfo {
        try await withStateServiceClient { client in
            let request = Sui_Rpc_V2_GetCoinInfoRequest.with {
                $0.coinType = coinType
            }

            let response = try await rpc {
                try await client.getCoinInfo(
                    request: ClientRequest(message: request),
                    options: self.callOptions
                )
            }

            let isNative = try MoveTypeTag.canonicalCoinType(coinType)
                == MoveTypeTag.canonicalCoinType("0x2::sui::SUI")

            return TokenInfo(
                decimals: UInt8(response.metadata.decimals),
                name: response.metadata.name,
                isNative: isNative,
                symbol: response.metadata.symbol
            )
        }
    }

    /// Reads `address`'s native SUI balance —
    /// ``coinBalance(of:coinType:)`` with the default `"0x2::sui::SUI"`
    /// coin type.
    ///
    /// - Parameter address: The account to read the balance of.
    /// - Returns: The balance, in MIST (SUI's smallest unit).
    /// - Throws: ``BlockchainClientError`` on a transport, RPC, or
    ///   decoding failure.
    public func nativeBalance(of address: SuiAddress) async throws -> UInt64 {
        try await coinBalance(of: address)
    }

    /// Lists objects owned by `owner`.
    ///
    /// - Parameter owner: The account to list owned objects for.
    /// - Returns: The owner's objects (a single page — up to the node's
    ///   default page size).
    /// - Throws: ``BlockchainClientError`` on a transport, RPC, or
    ///   decoding failure.
    public func getOwnedObjects(_ owner: SuiAddress) async throws -> [Sui_Rpc_V2_Object] {
        try await withStateServiceClient { client in
            let request = Sui_Rpc_V2_ListOwnedObjectsRequest.with {
                $0.owner = owner.string
            }

            let response = try await rpc {
                try await client.listOwnedObjects(
                    request: ClientRequest(message: request),
                    options: self.callOptions
                )
            }

            return response.objects
        }
    }

    /// Reads a Move object's on-chain state directly — the general
    /// "read arbitrary object data" entry point. A caller interprets
    /// `object.json`/`object.objectType`/`object.contents` itself. Unlike
    /// ``EthereumRPCClient/call(to:data:)``, this needs no simulated
    /// execution — a Sui object's fields are plain on-chain data,
    /// directly queryable, not storage a getter function has to run
    /// against.
    ///
    /// - Parameters:
    ///   - id: The object's ID.
    ///   - readMask: Which of the object's fields to populate, e.g.
    ///     `["json", "object_type"]`. Defaults to the node's own default
    ///     (`object_id,version,digest`) when empty.
    /// - Returns: The object.
    /// - Throws: ``BlockchainClientError`` on a transport, RPC, or
    ///   decoding failure.
    public func object(id: String, readMask: [String] = []) async throws -> Sui_Rpc_V2_Object {
        try await withLedgerServiceClient { client in
            let request = Sui_Rpc_V2_GetObjectRequest.with {
                $0.objectID = id
                if !readMask.isEmpty {
                    $0.readMask = Google_Protobuf_FieldMask.with { $0.paths = readMask }
                }
            }

            let response = try await rpc {
                try await client.getObject(
                    request: ClientRequest(message: request),
                    options: self.callOptions
                )
            }

            return response.object
        }
    }

    /// Fetches multiple objects in one round trip via
    /// `LedgerService.batchGetObjects` — used to resolve a dapp
    /// transaction's unresolved object inputs (owner kind, shared
    /// `initial_shared_version`) before it can be built into BCS.
    ///
    /// - Parameters:
    ///   - ids: The objects' IDs. The node imposes its own cap on
    ///     request count; callers should batch at a reasonable size
    ///     (e.g. 50) themselves.
    /// Each lookup populates `object_id,version,digest,owner`.
    /// - Returns: One object per input id, in the same order as `ids`.
    /// - Throws: ``BlockchainClientError`` on a transport, RPC, or
    ///   decoding failure, or if any individual object lookup failed
    ///   (e.g. the object doesn't exist) — there is no partial result.
    public func objects(ids: [String]) async throws -> [SuiObjectInfo] {
        try await withLedgerServiceClient { client in
            let request = Sui_Rpc_V2_BatchGetObjectsRequest.with {
                $0.requests = ids.map { id in
                    Sui_Rpc_V2_GetObjectRequest.with {
                        $0.objectID = id
                        $0.readMask = Google_Protobuf_FieldMask.with {
                            $0.paths = ["object_id", "version", "digest", "owner"]
                        }
                    }
                }
            }

            let response = try await rpc {
                try await client.batchGetObjects(
                    request: ClientRequest(message: request),
                    options: self.callOptions
                )
            }

            return try response.objects.map { result in
                guard case .object(let object)? = result.result else {
                    throw BlockchainClientError.decodingFailed(reason: "object lookup failed: \(result.error.message)")
                }

                let owner: SuiObjectInfo.Owner

                switch object.owner.kind {
                case .address:
                    owner = .address(try SuiAddress(string: object.owner.address))
                case .object:
                    owner = .object(try SuiAddress(string: object.owner.address))
                case .immutable:
                    owner = .immutable
                case .shared:
                    owner = .shared(initialSharedVersion: object.owner.version)
                case .unknown, .consensusAddress, .UNRECOGNIZED:
                    owner = .unsupported
                }

                return SuiObjectInfo(
                    objectId: try Data(hexString: object.objectID),
                    version: object.version,
                    digest: try Base58.decode(object.digest),
                    owner: owner
                )
            }
        }
    }

    /// Reads a Move function's signature via
    /// `MovePackageService.getFunction` — used to resolve a dapp
    /// transaction's untyped `MoveCall` arguments (pure-value BCS
    /// encoding, shared-object mutability) before it can be built into
    /// BCS.
    ///
    /// - Parameters:
    ///   - package: The function's package ID.
    ///   - module: The function's module name.
    ///   - name: The function name.
    /// - Returns: The function's descriptor, including its parameter
    ///   types.
    /// - Throws: ``BlockchainClientError`` on a transport, RPC, or
    ///   decoding failure.
    public func moveFunction(package: String, module: String, name: String) async throws -> SuiMoveFunctionSignature {
        try await withMovePackageServiceClient { client in
            let request = Sui_Rpc_V2_GetFunctionRequest.with {
                $0.packageID = package
                $0.moduleName = module
                $0.name = name
            }

            let response = try await rpc {
                try await client.getFunction(
                    request: ClientRequest(message: request),
                    options: self.callOptions
                )
            }

            return SuiMoveFunctionSignature(parameters: response.function.parameters.map(Self.convert))
        }
    }

    private static func convert(_ signature: Sui_Rpc_V2_OpenSignature) -> SuiMoveParameter {
        let reference: SuiMoveParameter.Reference

        switch signature.reference {
        case .immutable:
            reference = .immutable
        case .mutable:
            reference = .mutable
        case .unknown, .UNRECOGNIZED:
            reference = .none
        }

        return SuiMoveParameter(reference: reference, body: convert(signature.body))
    }

    private static func convert(_ body: Sui_Rpc_V2_OpenSignatureBody) -> SuiMoveTypeBody {
        switch body.type {
        case .address:
            return .address
        case .bool:
            return .bool
        case .u8:
            return .u8
        case .u16:
            return .u16
        case .u32:
            return .u32
        case .u64:
            return .u64
        case .u128:
            return .u128
        case .u256:
            return .u256
        case .datatype:
            return .datatype(typeName: body.typeName, typeParameters: body.typeParameterInstantiation.map(convert))
        case .parameter:
            return .typeParameter(Int(body.typeParameter))
        case .vector:
            guard let element = body.typeParameterInstantiation.first else {
                return .unsupported
            }

            return .vector(convert(element))
        case .unknown, .UNRECOGNIZED:
            return .unsupported
        }
    }

    /// Broadcasts an already-signed transaction.
    ///
    /// - Parameters:
    ///   - transactionData: The raw BCS-encoded `TransactionData` bytes
    ///     that were signed, e.g. the bytes passed to
    ///     ``SuiPKeySigner/sign(transaction:)``.
    ///   - signature: The serialized signature over `transactionData`,
    ///     e.g. from ``SuiPKeySigner/sign(transaction:)``.
    /// - Returns: The executed transaction's digest.
    /// - Throws: ``BroadcastError``. The outcome is also unknown if the reply names another transaction or none.
    public func broadcast(transactionData: Data, signature: Data) async throws(BroadcastError) -> String {
        // The default read mask (`effects.status,checkpoint`) omits
        // `digest` entirely, so without this the returned digest is
        // empty and unusable for a follow-up `GetTransaction` call.
        try await execute(transactionData: transactionData, signature: signature, paths: ["digest"]).digest
    }

    /// Executes a signed transaction exactly like ``broadcast(transactionData:signature:)``,
    /// but also requests and returns the transaction's raw BCS-encoded
    /// `TransactionEffects` from the same execute call — no separate
    /// follow-up RPC — for callers that need the full Wallet Standard
    /// `sui:signAndExecuteTransaction` response shape (`bytes`,
    /// `signature`, `digest`, `effects`), not just a digest.
    ///
    /// This is a Sui-specific extra, not part of
    /// ``BlockchainClientProtocol`` — every other chain's broadcast only
    /// ever returns an identifier string, and adding an effects-shaped
    /// return to that shared, cross-chain protocol would be a much
    /// larger, unrelated change.
    ///
    /// - Parameters:
    ///   - transactionData: The raw BCS-encoded `TransactionData` bytes.
    ///   - signature: The serialized signature over `transactionData`.
    /// - Returns: The executed transaction's digest and raw BCS-encoded
    ///   `TransactionEffects`, never empty.
    /// - Throws: ``BroadcastError``. The outcome is also unknown if the reply names another transaction or none, or
    ///   has no effects.
    public func executeTransactionWithEffects(
        transactionData: Data, signature: Data
    ) async throws(BroadcastError) -> (digest: String, effects: Data) {
        let transaction = try await execute(
            transactionData: transactionData,
            signature: signature,
            paths: ["digest", "transaction.effects.bcs"]
        ) { transaction in
            guard !transaction.effects.bcs.value.isEmpty else {
                throw BlockchainClientError.invalidResponse(reason: "The reply has no transaction effects.")
            }
        }

        return (digest: transaction.digest, effects: transaction.effects.bcs.value)
    }

    /// The digest of a transaction, which is its identifier.
    static func identifier(of transactionData: Data) -> String {
        Base58.encode(SuiProgrammableTransaction.digest(ofTransactionData: transactionData))
    }

    /// - Parameter validate: Throws if the reply about the right transaction can't be used. It was still sent.
    private func execute(
        transactionData: Data,
        signature: Data,
        paths: [String],
        validate: (Sui_Rpc_V2_ExecutedTransaction) throws -> Void = { _ in }
    ) async throws(BroadcastError) -> Sui_Rpc_V2_ExecutedTransaction {
        let request = Sui_Rpc_V2_ExecuteTransactionRequest.with {
            $0.transaction = Sui_Rpc_V2_Transaction.with {
                $0.bcs = Sui_Rpc_V2_Bcs.with { $0.value = transactionData }
            }

            $0.signatures = [
                Sui_Rpc_V2_UserSignature.with {
                    $0.bcs = Sui_Rpc_V2_Bcs.with { $0.value = signature }
                }
            ]

            $0.readMask.paths = paths
        }

        let client = try preparingBroadcast {
            Sui_Rpc_V2_TransactionExecutionService.Client(wrapping: try grpcClient())
        }

        var transaction = Sui_Rpc_V2_ExecutedTransaction()
        let digest = Self.identifier(of: transactionData)
        let submission = Submission(identifier: digest, translate: Self.remapped)

        _ = try await submission.run { log in
            transaction = try await rpc(replay: .never, log: log) {
                try await client.executeTransaction(
                    request: ClientRequest(message: request),
                    options: self.callOptions
                )
            }.transaction

            // Base58 is case-sensitive.
            guard transaction.digest == digest else {
                throw BlockchainClientError.invalidResponse(reason: "The reply doesn't confirm the transaction.")
            }

            try validate(transaction)
            return .accepted
        }

        return transaction
    }

    /// The pooled, long-lived gRPC client for this endpoint (see
    /// ``SuiGRPCClientPool``).
    func grpcClient() throws -> SuiGRPCClientPool.Client {
        try SuiGRPCClientPool.shared.client(for: .init(host: host, port: port, useTLS: useTLS))
    }

    func withStateServiceClient<Result: Sendable>(
        _ body: @escaping (Sui_Rpc_V2_StateService.Client<HTTP2ClientTransport.Posix>) async throws -> Result
    ) async throws -> Result {
        try await withRemappedErrors {
            try await body(Sui_Rpc_V2_StateService.Client(wrapping: try grpcClient()))
        }
    }

    func withLedgerServiceClient<Result: Sendable>(
        _ body: @escaping (Sui_Rpc_V2_LedgerService.Client<HTTP2ClientTransport.Posix>) async throws -> Result
    ) async throws -> Result {
        try await withRemappedErrors {
            try await body(Sui_Rpc_V2_LedgerService.Client(wrapping: try grpcClient()))
        }
    }

    func withMovePackageServiceClient<Result: Sendable>(
        _ body: @escaping (Sui_Rpc_V2_MovePackageService.Client<HTTP2ClientTransport.Posix>) async throws -> Result
    ) async throws -> Result {
        try await withRemappedErrors {
            try await body(Sui_Rpc_V2_MovePackageService.Client(wrapping: try grpcClient()))
        }
    }

    func withTransactionExecutionServiceClient<Result: Sendable>(
        _ body: @escaping (Sui_Rpc_V2_TransactionExecutionService.Client<HTTP2ClientTransport.Posix>) async throws
            -> Result
    ) async throws -> Result {
        try await withRemappedErrors {
            try await body(Sui_Rpc_V2_TransactionExecutionService.Client(wrapping: try grpcClient()))
        }
    }

    func withSubscriptionServiceClient<Result: Sendable>(
        _ body: @escaping (Sui_Rpc_V2_SubscriptionService.Client<HTTP2ClientTransport.Posix>) async throws -> Result
    ) async throws -> Result {
        try await withRemappedErrors {
            try await body(Sui_Rpc_V2_SubscriptionService.Client(wrapping: try grpcClient()))
        }
    }
}

extension SuiGRPCClient {
    /// Runs `body`, translating what it throws with ``remapped(_:)``.
    func withRemappedErrors<Result: Sendable>(_ body: () async throws -> Result) async throws -> Result {
        do {
            return try await body()
        } catch {
            throw Self.remapped(error)
        }
    }

    /// Translates an `RPCError` (a gRPC `Status` the node returned) into
    /// ``BlockchainClientError/rpcError(code:message:)``, and RequestPool's errors as everywhere else.
    static func remapped(_ error: any Error) -> any Error {
        switch BlockchainClientError.translated(error) {
        case let error as BlockchainClientError: error
        case is CancellationError: CancellationError()
        case let error as RPCError where error.code == .resourceExhausted:
            BlockchainClientError.quotaExceeded(code: error.code.rawValue, message: error.message, retryAfter: nil)
        case let error as RPCError:
            BlockchainClientError.rpcError(code: error.code.rawValue, message: error.message)
        default: BlockchainClientError.transportError(reason: error.localizedDescription)
        }
    }
}

extension SuiGRPCClient {
    /// Lists all owned `Coin<coinType>` objects for `address`, sorted by
    /// balance descending (largest first).
    ///
    /// Uses `StateService.listOwnedObjects` with an `objectType` filter of
    /// `"0x2::coin::Coin<coinType>"` and reads `objectId`, `version`,
    /// `digest`, and `balance` for each result. Object IDs are decoded from
    /// `0x`-hex with a local hexadecimal decoder; digests from Base58 (the Sui
    /// gRPC API uses Base58 for digests, unlike `0x`-hex everywhere else).
    ///
    /// - Parameters:
    ///   - address: The account to list coins for.
    ///   - coinType: The coin type to query, e.g. `"0x2::sui::SUI"` or a
    ///     custom Move coin type string.
    /// - Returns: The account's owned coins of the given type, each carrying
    ///   an object reference and balance, sorted largest-balance-first.
    /// - Throws: ``BlockchainClientError`` on a transport, RPC, or decoding
    ///   failure.
    public func ownedCoins(of address: SuiAddress, coinType: String) async throws -> [SuiCoinObject] {
        try await withStateServiceClient { stateClient in
            var coins: [SuiCoinObject] = []
            var pageToken = Data()

            repeat {
                let pageRequest = Sui_Rpc_V2_ListOwnedObjectsRequest.with {
                    $0.owner = address.string
                    $0.objectType = "0x2::coin::Coin<\(coinType)>"
                    $0.readMask = Google_Protobuf_FieldMask.with {
                        $0.paths = ["object_id", "version", "digest", "balance"]
                    }

                    if !pageToken.isEmpty { $0.pageToken = pageToken }
                }

                let response = try await rpc {
                    try await stateClient.listOwnedObjects(
                        request: ClientRequest(message: pageRequest),
                        options: self.callOptions
                    )
                }

                let page = try response.objects.map { object in
                    SuiCoinObject(
                        reference: SuiObjectReference(
                            objectId: try Data(hexString: object.objectID),
                            version: object.version,
                            digest: try Base58.decode(object.digest)
                        ),
                        balance: object.balance
                    )
                }

                coins.append(contentsOf: page)
                pageToken = response.nextPageToken
            } while !pageToken.isEmpty

            return coins.sorted {
                $0.balance > $1.balance
            }
        }
    }

    /// Fetches the current epoch's `reference_gas_price` (MIST per gas unit)
    /// via `LedgerService.getEpoch` with a narrow read mask.
    public func referenceGasPrice() async throws -> UInt64 {
        try await withLedgerServiceClient { ledger in
            let request = Sui_Rpc_V2_GetEpochRequest.with {
                $0.readMask = Google_Protobuf_FieldMask.with { $0.paths = ["reference_gas_price"] }
            }

            let response = try await rpc {
                try await ledger.getEpoch(
                    request: ClientRequest(message: request),
                    options: self.callOptions
                )
            }

            return response.epoch.referenceGasPrice
        }
    }

    /// Simulates `transactionData` (unsigned BCS `TransactionData`) and
    /// returns its gas cost.
    public func gasCostSummary(transactionData: Data) async throws -> SuiGasCostSummary {
        let cost = try await simulateGasCost(transactionData: transactionData)
        return SuiGasCostSummary(
            computationCost: cost.computationCost, storageCost: cost.storageCost, storageRebate: cost.storageRebate
        )
    }

    /// Simulates `transactionData` via
    /// `TransactionExecutionService.simulateTransaction` and returns the
    /// resulting `GasCostSummary` (`computation_cost`, `storage_cost`,
    /// `storage_rebate`, `non_refundable_storage_fee`).
    func simulateGasCost(transactionData: Data) async throws -> Sui_Rpc_V2_GasCostSummary {
        try await withTransactionExecutionServiceClient { client in
            let request = Sui_Rpc_V2_SimulateTransactionRequest.with {
                $0.transaction = Sui_Rpc_V2_Transaction.with {
                    $0.bcs = Sui_Rpc_V2_Bcs.with { $0.value = transactionData }
                }

                // Request only the gas summary — avoids deserialising the
                // full object/event lists the node would otherwise populate.
                $0.readMask = Google_Protobuf_FieldMask.with {
                    $0.paths = ["transaction.effects.gas_used"]
                }
            }

            let response = try await rpc {
                try await client.simulateTransaction(
                    request: ClientRequest(message: request),
                    options: self.callOptions
                )
            }

            return response.transaction.effects.gasUsed
        }
    }

    var endpoint: RequestEndpoint {
        KnownEndpoints.sui(host: host, port: port)
    }

    /// Sends one request, on the calling activity's channel. Only this call is sent again after a quota
    /// refusal, not a pagination loop around it.
    func rpc<Response: Sendable>(
        replay: ReplayPolicy = .reads,
        log: AttemptLog? = nil,
        _ call: @escaping @Sendable () async throws -> Response
    ) async throws -> Response {
        try await RequestChannel.ambient.perform(
            on: endpoint,
            replay: replay,
            log: log,
            classify: Self.classifier(endpoint.rateScope.id),
            operation: call
        )
    }

    /// Says what an error means for the node at `scope`.
    static func classifier(_ scope: ScopeId) -> @Sendable (any Error) -> AttemptOutcome {
        { error in
            switch error {
            case let error as RPCError:
                switch error.code {
                case .resourceExhausted: .quota(.rate(scope))
                // The node judged the request. With any other status it may have executed it.
                case .alreadyExists, .failedPrecondition, .invalidArgument, .notFound, .outOfRange,
                     .permissionDenied, .unauthenticated, .unimplemented: .failed
                default: .lost
                }

            case BlockchainClientError.quotaExceeded: .quota(.rate(scope))
            default: .lost
            }
        }
    }
} // swiftlint:disable:this file_length
