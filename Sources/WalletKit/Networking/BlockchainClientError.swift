//
//  BlockchainClientError.swift
//  WalletKit
//
//  Created by Andrey Yurkevich on 17/08/2026.
//  Copyright © 2026 Reefr Wallet. All rights reserved.
//

import Foundation
import RequestPool

/// Failures from talking to a blockchain node — JSON-RPC (Ethereum) or
/// gRPC (Sui).
///
/// Kept deliberately separate from ``WalletKitError``, which represents
/// wallet and hardware-device operations rather than node communication.
public enum BlockchainClientError: Error, Equatable {
    /// The underlying transport (`URLSession`, a gRPC channel) failed
    /// before a response was received — no connectivity, a timeout, TLS
    /// failure, etc. `reason` is the underlying error's description.
    case transportError(reason: String)

    /// The transport succeeded but the response wasn't usable — a
    /// non-2xx HTTP status, or a response missing both `result` and
    /// `error`. `reason` describes what went wrong.
    case invalidResponse(reason: String)

    /// The node explicitly rejected the call — a JSON-RPC `error` object
    /// or a gRPC `Status`. `code` is the JSON-RPC error code or the gRPC
    /// status code's raw value; `message` is the node's message.
    case rpcError(code: Int, message: String)

    /// The node answered with an HTTP 5xx, so whether it processed the call is unknown. Unlike
    /// ``rpcError(code:message:)`` it is never a definite rejection.
    case serverError(status: Int)

    /// The call succeeded and returned a result, but it couldn't be
    /// parsed into the shape the caller expected (bad hex, wrong ABI word
    /// count, ...). `reason` describes what went wrong.
    case decodingFailed(reason: String)

    /// The node rejected the call because this app is over its quota
    /// (rate limit). `retryAfter` is the cooldown the node asked for, if any.
    /// Unlike ``rpcError(code:message:)`` this survives provider metadata
    /// the code and message don't carry.
    case quotaExceeded(code: Int, message: String, retryAfter: Duration?)

    /// The call waited too long in a queue or cooldown. No attempt was sent.
    case notSent(WaitFailure)

    /// The call gave up waiting to be sent again. An earlier attempt was refused or failed.
    case interrupted(WaitFailure)
}

extension BlockchainClientError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case let .decodingFailed(reason): "Unexpected node result: \(reason)"
        case let .interrupted(failure): "Gave up retrying: \(failure.reason)"
        case let .invalidResponse(reason): "Invalid node response: \(reason)"
        case let .notSent(failure): "The request wasn't sent: \(failure.reason)"
        case let .quotaExceeded(code, message, _): "Node rate limit exceeded (\(code)): \(message)"
        case let .serverError(status): "The node failed to answer (HTTP \(status))"
        case let .rpcError(code, message): "Node rejected the request (\(code)): \(message)"
        case let .transportError(reason): "Couldn't reach the node: \(reason)"
        }
    }
}

extension BlockchainClientError {
    /// Translates what RequestPool throws, with cancellation as `CancellationError`. Other errors pass through.
    static func translated(_ error: any Error) -> any Error {
        switch error {
        case RequestPoolError.interrupted(.cancelled), RequestPoolError.notSent(.cancelled): CancellationError()
        case let RequestPoolError.interrupted(failure): Self.interrupted(failure)
        case let RequestPoolError.notSent(failure): Self.notSent(failure)
        case let TransportError.connection(error, _): Self.transportError(reason: error.localizedDescription)
        case let TransportError.invalidReply(reason): Self.invalidResponse(reason: reason)
        case let TransportError.quota(signal, reply): Self.quotaExceeded(signal, reply)
        case let TransportError.status(reply) where reply.status >= 500: Self.serverError(status: reply.status)
        case let TransportError.status(reply):
            Self.invalidResponse(reason: "HTTP \(reply.status): \(reply.excerpt)")
        case let error as ConnectionFailure where error.isCancellation: CancellationError()
        case let error as ConnectionFailure: Self.transportError(reason: error.reason)
        case let error as JSONRPCError:
            error.quota.map {
                Self.quotaExceeded(code: error.code, message: error.message, retryAfter: $0.end.delay)
            } ?? Self.rpcError(code: error.code, message: error.message)
        default: error
        }
    }

    static func quotaExceeded(_ signal: QuotaSignal, _ reply: HTTPReply) -> BlockchainClientError {
        .quotaExceeded(
            code: reply.status,
            message: reply.excerpt,
            retryAfter: signal.end.delay
        )
    }
}

/// No connection could be made, so nothing was sent.
struct ConnectionFailure: Error {
    /// Whether the caller gave up, rather than the server.
    var isCancellation = false
    let reason: String
}

extension HTTPReply {
    /// The start of the body, for error messages.
    var excerpt: String {
        String(decoding: data.prefix(500), as: UTF8.self)
    }
}

/// Runs `operation`, throwing ``BlockchainClientError`` in place of RequestPool's errors.
func translatingErrors<Value>(_ operation: () async throws -> Value) async throws -> Value {
    do {
        return try await operation()
    } catch {
        throw BlockchainClientError.translated(error)
    }
}

public extension Error {
    /// Whether this failure means a server is rate-limiting this app: it refused the call for quota, or the call
    /// gave up waiting out such a refusal.
    var isQuotaExceeded: Bool {
        switch self as any Error {
        case BlockchainClientError.interrupted(.paused), BlockchainClientError.notSent(.paused),
             BlockchainClientError.quotaExceeded, RequestPoolError.interrupted(.paused),
             RequestPoolError.notSent(.paused), TransportError.quota:
            true
        case let error as JSONRPCError: error.quota != nil
        case let error as BroadcastError: error.underlying.isQuotaExceeded
        default: false
        }
    }
}

extension Error {
    /// Whether asking the same server another way would only make things worse: the call was cancelled, refused
    /// for quota, or gave up waiting.
    var rulesOutFallback: Bool {
        switch self as any Error {
        case is CancellationError, BlockchainClientError.interrupted, BlockchainClientError.notSent: true
        default: isQuotaExceeded
        }
    }
}

private extension QuotaSignal.End {
    var delay: Duration? {
        switch self {
        case let .after(delay): delay
        case let .at(date): .seconds(max(0, date.timeIntervalSinceNow))
        case .unknown: nil
        }
    }
}

private extension WaitFailure {
    var reason: String {
        switch self {
        case .cancelled: "cancelled"
        case .paused: "the server's rate limit is in effect"
        case .queueTimeout: "too many requests are waiting for this server"
        case .streamLimit: "too many open streams to this server"
        case .tooLarge: "it is larger than the server's rate limit allows"
        }
    }
}
