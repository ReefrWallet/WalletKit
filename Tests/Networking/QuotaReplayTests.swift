// Retries of the transports without HTTP: Sui gRPC's `rpc` and streams, and Electrum's `call`.
// Each test has its own pool, and waits out that pool's real cooldowns.

import Foundation
import GRPCCore
import RequestPool
import Testing
@testable import WalletKit

private func isolated<Value: Sendable>(_ body: () async throws -> Value) async throws -> Value {
    try await RequestPool(storage: .none).channel("test").run("test", priority: .standard, operation: body)
}

struct SuiReplayTests {
    private static let exhausted = RPCError(code: .resourceExhausted, message: "quota")
    private let client = SuiGRPCClient(host: "example.com")

    @Test func aReadIsReplayedAfterResourceExhausted() async throws {
        let log = CallLog()

        let value: Int = try await isolated {
            try await client.rpc {
                if log.record() < 3 {
                    throw Self.exhausted
                }

                return 7
            }
        }

        #expect(value == 7)
        #expect(log.calls.count == 3)
    }

    @Test func aReadGivesUpAfterFourAttemptsWithAQuotaError() async throws {
        let log = CallLog()

        await #expect(throws: BlockchainClientError.quotaExceeded(code: 8, message: "quota", retryAfter: nil)) {
            try await isolated {
                try await client.withRemappedErrors {
                    let _: Int = try await client.rpc {
                        log.record()
                        throw Self.exhausted
                    }
                }
            }
        }

        #expect(log.calls.count == 4)
    }

    @Test func aSubmissionIsNeverReplayedAndItsOutcomeIsUnknown() async throws {
        let log = CallLog()

        let error = await broadcastFailure {
            try await isolated {
                try await Submission(identifier: "digest", translate: SuiGRPCClient.remapped).run { attempts in
                    let _: Int = try await client.rpc(replay: .never, log: attempts) {
                        log.record()
                        throw Self.exhausted
                    }

                    return .accepted
                }
            }
        }

        #expect(error?.unknownIdentifier == "digest")
        #expect(error?.isQuotaExceeded == true)
        #expect(log.calls.count == 1)
    }

    /// Only a status that judges the request is a rejection: after any other one the node may have executed it.
    @Test(arguments: [
        (RPCError.Code.invalidArgument, true), (.failedPrecondition, true), (.notFound, true),
        (.deadlineExceeded, false), (.internalError, false), (.unavailable, false), (.unknown, false)
    ])
    func aStatusThatDoesNotJudgeTheTransactionLeavesItsOutcomeUnknown(code: RPCError.Code, isRejection: Bool) async {
        let error = await broadcastFailure {
            try await isolated {
                try await Submission(identifier: "digest", translate: SuiGRPCClient.remapped).run { attempts in
                    let _: Int = try await client.rpc(replay: .never, log: attempts) {
                        throw RPCError(code: code, message: "x")
                    }

                    return .accepted
                }
            }
        }

        #expect(error?.isRejected == isRejection)
        #expect(error?.unknownIdentifier == (isRejection ? nil : "digest"))
    }

    @Test func onlyTheFailedPageOfAPaginationLoopIsReplayed() async throws {
        let log = CallLog()

        try await isolated {
            var page = 0

            repeat {
                let current = page

                page = try await client.rpc {
                    if log.record("page \(current)") == 2 {
                        throw Self.exhausted
                    }

                    return (current + 1) % 3
                }
            } while page != 0
        }

        #expect(log.calls == ["page 0", "page 1", "page 1", "page 2"])
    }

    @Test func otherRPCErrorsAreNotRetried() async throws {
        let log = CallLog()

        await #expect(throws: RPCError.self) {
            let _: Int = try await isolated {
                try await client.rpc {
                    log.record()
                    throw RPCError(code: .unavailable, message: "down")
                }
            }
        }

        #expect(log.calls.count == 1)
    }

    @Test func cancellationPassesThroughTheErrorMapping() async throws {
        await #expect(throws: CancellationError.self) {
            try await client.withRemappedErrors {
                throw CancellationError()
            }
        }

        await #expect(throws: CancellationError.self) {
            try await client.withRemappedErrors {
                throw RequestPoolError.notSent(.cancelled)
            }
        }
    }
}

struct ElectrumReplayTests {
    private static let quota = BlockchainClientError.quotaExceeded(
        code: -101, message: "excessive resource usage", retryAfter: nil
    )

    private func connection(
        _ log: CallLog,
        reply: @escaping @Sendable (_ attempt: Int) throws -> String
    ) -> ElectrumConnection {
        ElectrumConnection(host: "example.com", port: 50002, useTLS: true) { method, _ in
            try reply(log.record(method))
        }
    }

    @Test func aQuotaReplyIsReplayedAndTheSecondAttemptSucceeds() async throws {
        let log = CallLog()
        let connection = connection(log) { attempt in
            if attempt == 1 {
                throw Self.quota
            }

            return "ok"
        }

        let result = try await isolated {
            try await connection.call(method: "blockchain.scripthash.get_history", params: ["x"]) as? String
        }

        #expect(result == "ok")
        #expect(log.calls.count == 2)
    }

    private func broadcast(
        _ log: CallLog,
        reply: @escaping @Sendable (Int) throws -> String
    ) async -> BroadcastError? {
        let client = ElectrumClient(connection: connection(log, reply: reply))

        return await broadcastFailure {
            try await isolated {
                try await Submission(identifier: "txid").run { log in
                    try await client.submit(rawTransactionHex: "00", identifier: "txid", log: log)
                }
            }
        }
    }

    @Test func aBroadcastIsNeverReplayedAndItsOutcomeIsUnknown() async throws {
        let log = CallLog()
        let error = await broadcast(log) { _ in throw Self.quota }

        #expect(error?.unknownIdentifier == "txid")
        #expect(log.calls.count == 1)
    }

    @Test func aBroadcastTheServerRefusesIsRejectedAndADuplicateAccepted() async throws {
        let rejected = await broadcast(CallLog()) { _ in
            throw BlockchainClientError.rpcError(code: 1, message: "bad-txns-inputs-missingorspent")
        }

        let duplicate = await broadcast(CallLog()) { _ in
            throw BlockchainClientError.rpcError(code: 1, message: "txn-already-in-mempool")
        }

        #expect(rejected?.isRejected == true)
        #expect(duplicate == nil)
    }

    /// Old servers return bitcoind's refusal as the result.
    @Test func aBroadcastIsAcceptedOnlyIfTheReplyIsItsTxid() async throws {
        let accepted = await broadcast(CallLog()) { _ in "txid" }
        let other = await broadcast(CallLog()) { _ in "the transaction was rejected by network rules." }

        #expect(accepted == nil)
        #expect(other?.unknownIdentifier == "txid")
    }

    @Test func aBroadcastWithoutAConnectionWasNotSentAndALostOneIsUnknown() async throws {
        let offline = await broadcast(CallLog()) { _ in throw ConnectionFailure(reason: "offline") }
        let lost = await broadcast(CallLog()) { _ in throw BlockchainClientError.transportError(reason: "closed") }

        #expect(offline?.isNotSent == true)
        #expect(lost?.unknownIdentifier == "txid")
    }

    @Test func otherErrorsAreNotReplayed() async throws {
        let log = CallLog()
        let error = BlockchainClientError.rpcError(code: 1, message: "bad request")
        let connection = connection(log) { _ in throw error }

        await #expect(throws: error) {
            try await isolated {
                _ = try await connection.call(method: "blockchain.headers.subscribe", params: [])
            }
        }

        #expect(log.calls.count == 1)
    }
}

struct SuiSubscriptionReplayTests {
    private static let quota = BlockchainClientError.quotaExceeded(code: 8, message: "quota", retryAfter: nil)
    private let client = SuiGRPCClient(host: "example.com")

    /// Runs `subscribe` like a subscription and collects what the stream yields.
    private func run(
        subscribe: @escaping @Sendable (
            _ onMessage: @escaping @Sendable (BlockchainTransactionHead?) async -> Void
        ) async throws -> Void
    ) async throws -> (heads: [UInt64], error: (any Error)?, status: RequestStatus) {
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: BlockchainTransactionHead.self)
        let channel = RequestPool(storage: .none).channel("test")

        await channel.run("test", priority: .standard) {
            do {
                try await client.runSubscription(yielding: continuation, subscribe: subscribe)
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }

        var heads: [UInt64] = []

        do {
            for try await head in stream {
                heads.append(head.height)
            }
        } catch {
            return (heads, error, channel.status)
        }

        return (heads, nil, channel.status)
    }

    /// The pause reaches the pool, so the polling fallback waits out the cooldown.
    @Test func aQuotaErrorAfterTheFirstHeadPausesTheNodeAndIsThrownWithoutReplay() async throws {
        let log = CallLog()

        let outcome = try await run { deliver in
            log.record()
            await deliver(BlockchainTransactionHead(height: 42))
            throw Self.quota
        }

        #expect(outcome.heads == [42])
        #expect(outcome.error?.isQuotaExceeded == true)
        #expect(log.calls.count == 1)

        guard case .paused? = outcome.status.limits[client.endpoint.rateScope.id] else {
            Issue.record("expected a pause, got \(outcome.status.limits)")
            return
        }
    }

    @Test func aQuotaErrorBeforeAnyHeadIsRetriedUntilTheStreamOpens() async throws {
        let log = CallLog()

        let outcome = try await run { deliver in
            if log.record() < 3 {
                throw Self.quota
            }

            await deliver(BlockchainTransactionHead(height: 7))
        }

        #expect(outcome.heads == [7])
        #expect(outcome.error == nil)
        #expect(log.calls.count == 3)
    }

    @Test func otherStreamErrorsAreNotRetried() async throws {
        let log = CallLog()

        let outcome = try await run { _ in
            log.record()
            throw BlockchainClientError.rpcError(code: 14, message: "unavailable")
        }

        #expect(outcome.heads.isEmpty)
        #expect(outcome.error as? BlockchainClientError == .rpcError(code: 14, message: "unavailable"))
        #expect(log.calls.count == 1)
    }
}
