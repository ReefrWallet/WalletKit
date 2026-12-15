//
//  JSONRPCClient.swift
//  WalletKit
//
//  Created by Andrey Yurkevich on 17/08/2026.
//  Copyright © 2026 Reefr Wallet. All rights reserved.
//

import Foundation
import RequestPool

/// A JSON-RPC 2.0 node reached over HTTPS POST, through the shared request pool.
struct JSONRPCClient {
    /// A result, or why it isn't what the caller expects. Keeps a reply of the wrong shape apart from one that
    /// isn't JSON-RPC at all.
    private struct Reply<Value: Decodable>: Decodable, @unchecked Sendable {
        let result: Result<Value, any Error>

        init(from decoder: any Decoder) throws {
            result = Result { try decoder.singleValueContainer().decode(Value.self) }
                .mapError { BlockchainClientError.decodingFailed(reason: $0.localizedDescription) }
        }
    }

    let endpoint: URL
    /// `nil` for the request pool's own.
    var session: URLSession?

    private var node: JSONRPCNode {
        JSONRPCNode(url: endpoint, endpoint: KnownEndpoints.jsonRPC(endpoint))
    }

    /// Calls `method`, which must not change anything, and decodes its `result`.
    ///
    /// - Throws: ``BlockchainClientError``, or `CancellationError`.
    func call<Params: Encodable, Value: Decodable>(method: String, params: Params) async throws -> Value {
        try await translatingErrors {
            let reply: Reply<Value> = try await RequestChannel.ambient
                .call(method, params, on: node, replay: .reads, session: session)
            return try reply.result.get()
        }
    }

    /// Calls `method`, which must not change anything, with an already-JSON-encoded `params` value and returns
    /// the raw `result` JSON — for calls with no compile-time result type (a dapp bridge's read-only allowlist).
    ///
    /// - Throws: ``BlockchainClientError``, or `CancellationError`.
    func call(method: String, params: Data) async throws -> Data {
        try await translatingErrors {
            try await RequestChannel.ambient
                .callRaw(method, params: params, on: node, replay: .reads, session: session)
        }
    }

    /// Calls the same method with multiple parameter sets. Each result is a value or why there is none, so one
    /// refused item doesn't lose the others.
    ///
    /// - Throws: ``BlockchainClientError`` if nothing was answered, or `CancellationError`.
    func callBatch<Params: Encodable & Sendable, Value: Decodable>(
        method: String,
        params: [Params]
    ) async throws -> [Result<Value, any Error>] {
        try await translatingErrors {
            let replies: [Result<Reply<Value>, any Error>] = try await RequestChannel.ambient
                .callBatch(method, params, on: node, replay: .reads, session: session)
            return replies.map { $0.mapError(BlockchainClientError.translated).flatMap(\.result) }
        }
    }

    /// Sends a transaction. For ``Submission``, so RequestPool's errors aren't translated.
    func submit<Params: Encodable>(method: String, params: Params, log: AttemptLog) async throws {
        let _: String = try await RequestChannel.ambient
            .call(method, params, on: node, replay: .submission, session: session, log: log)
    }
}

extension Result where Failure == any Error {
    /// The value, or `nil` if the node answered this batch item with an error or something unreadable.
    ///
    /// - Throws: Anything else, such as a quota refusal: it says nothing about the item.
    func answer() throws -> Success? {
        switch self {
        case let .success(value):
            return value
        case .failure(BlockchainClientError.decodingFailed), .failure(BlockchainClientError.invalidResponse),
             .failure(BlockchainClientError.rpcError):
            return nil
        case let .failure(error):
            throw error
        }
    }

    /// The value, or `nil` for any failure.
    var value: Success? {
        try? get()
    }
}
