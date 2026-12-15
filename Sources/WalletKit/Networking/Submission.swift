//
//  Submission.swift
//  WalletKit
//
//  Copyright © 2026 Reefr Wallet. All rights reserved.
//

import Foundation
import RequestPool

/// Why a broadcast didn't return an identifier.
public enum BroadcastError: Error {
    /// Nothing reached the network, for example because the request waited too long in a queue. Safe to discard.
    case notSent(any Error)
    /// The transaction may have been accepted. Keep `identifier` and look it up; don't sign a replacement.
    case outcomeUnknown(identifier: String, reason: any Error)
    /// Definitely refused, and no earlier attempt can have been accepted.
    case rejected(any Error)

    /// What went wrong, usually a ``BlockchainClientError`` or ``WalletKitError``.
    public var underlying: any Error {
        switch self {
        case let .notSent(error), let .outcomeUnknown(_, error), let .rejected(error): error
        }
    }
}

extension BroadcastError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case let .notSent(error), let .rejected(error): error.localizedDescription
        case let .outcomeUnknown(_, error):
            "The transaction may have been sent; its result isn't known yet. \(error.localizedDescription)"
        }
    }
}

/// Sends one signed transaction and decides what became of it.
struct Submission {
    /// What a readable reply said.
    enum Verdict {
        /// Also for a duplicate of a transaction the server already has.
        case accepted
        case rejected(any Error)
    }

    /// The identifier computed from the signed bytes, whatever the server reports.
    let identifier: String
    /// Whether the provider documents that it blocks the requests it refuses for quota. If not, such a reply
    /// proves nothing: a proxy may send it after passing the request on.
    var throttlingIsRefusal = false
    /// Turns an error thrown by `send` into the one to report.
    var translate: (any Error) -> any Error = BlockchainClientError.translated

    /// Runs `send`, ahead of everything waiting for the same server.
    ///
    /// `send` passes the log to its one submitting request and leaves RequestPool's errors as they are, since
    /// they say whether the request was sent.
    func run(_ send: (AttemptLog) async throws -> Verdict) async throws(BroadcastError) -> String {
        let log = AttemptLog()
        let result: Result<Verdict, any Error>

        do {
            result = .success(try await RequestChannel.ambient.withPriority(.critical) { try await send(log) })
        } catch {
            result = .failure(error)
        }

        switch result {
        case .success(.accepted):
            return identifier

        case let .success(.rejected(error)):
            // The last attempt is the one that was rejected.
            let isUnknown = log.outcomes.dropLast().contains { trace(of: $0, error: error) == .possible }
            throw isUnknown ? .outcomeUnknown(identifier: identifier, reason: error) : .rejected(error)

        case let .failure(error):
            let traces = log.outcomes.map { trace(of: $0, error: error) }
            let reported = translate(error)

            if traces.contains(.possible) {
                throw .outcomeUnknown(identifier: identifier, reason: reported)
            }

            throw traces.contains(.refused) ? .rejected(reported) : .notSent(reported)
        }
    }

    /// What an attempt may have left on the server.
    private enum Trace {
        case none
        case possible
        case refused
    }

    /// - Parameter error: What the last attempt threw. Only that one can have ``AttemptOutcome/failed``.
    private func trace(of outcome: AttemptOutcome, error: any Error) -> Trace {
        switch outcome {
        case .failed: Self.isRefusal(error) ? .refused : .possible
        case .quota: throttlingIsRefusal ? .refused : .possible
        // A success that threw is a reply nobody could read.
        case .lost, .success, .unavailable: .possible
        case .unreachable: .none
        }
    }

    /// Whether a reply other than success says that the transaction wasn't accepted.
    private static func isRefusal(_ error: any Error) -> Bool {
        switch error {
        case let error as JSONRPCError:
            isRefusal(code: error.code, message: error.message)

        case let BlockchainClientError.rpcError(code, message):
            isRefusal(code: code, message: message)

        case let TransportError.status(reply):
            // 408: the server gave up on the request.
            (400 ..< 500).contains(reply.status) && reply.status != 408

        default:
            true
        }
    }

    private static func isRefusal(code: Int, message: String) -> Bool {
        // -32603 is an internal error; proxies also use it for a node that didn't answer them.
        code != -32603 && !["timed out", "timeout"].contains { message.localizedCaseInsensitiveContains($0) }
    }
}

extension Submission.Verdict {
    /// Accepted if the server's reply names the transaction. Other successful replies prove nothing: a proxy or a
    /// sign-in page also answers with HTTP 200.
    static func acknowledged(_ reported: String?, as identifier: String) throws -> Self {
        try requireMatch(reported, identifier)
        return .accepted
    }
}

/// Throws unless `reported`, from a server's reply, is the hexadecimal `identifier`.
func requireMatch(_ reported: String?, _ identifier: String) throws {
    guard
        let reported = reported?.trimmingCharacters(in: .whitespacesAndNewlines),
        reported.caseInsensitiveCompare(identifier) == .orderedSame
    else {
        throw BlockchainClientError.invalidResponse(reason: "The reply doesn't confirm the transaction.")
    }
}

/// Runs the steps of a broadcast that precede sending. What they throw means nothing was sent.
func preparingBroadcast<Value>(_ prepare: () throws -> Value) throws(BroadcastError) -> Value {
    do {
        return try prepare()
    } catch {
        throw .notSent(error)
    }
}
