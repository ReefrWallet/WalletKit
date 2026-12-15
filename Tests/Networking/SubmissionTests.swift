// What each chain's broadcast reports, against a server that loses, refuses and repeats things.

import Foundation
import RequestPool
import RequestPoolTestServer
import Testing
@testable import WalletKit
import WalletKitRust

// swiftlint:disable force_try

/// One chain's submission over HTTP and the replies its servers give.
struct SubmissionCase: CustomTestStringConvertible, Sendable {
    typealias Reply = @Sendable (TestRequest) -> TestReply

    let name: String
    /// Computed without WalletKit's client where that is practical.
    let identifier: String
    let accepted: Reply
    /// `nil` if the chain's server doesn't report duplicates.
    let duplicate: Reply?
    let rejected: Reply
    /// Whether HTTP 429 is documented as a refusal.
    var throttlingIsRefusal = false
    let broadcast: @Sendable (URL) async throws(BroadcastError) -> String
    /// The identifier as the app computes it before sending.
    let offlineIdentifier: @Sendable () throws -> String

    var testDescription: String { name }

    static let all: [SubmissionCase] = [aptos, cardano, esplora, ethereum, solana, ton, tron]
    static let replayedAfter503 = all.filter { $0.name != "TON" }

    private static func fixed(status: Int = 200, _ body: String) -> Reply {
        { _ in TestReply(status: status, body: body) }
    }

    static let usedSequenceNumber = TestReply(
        status: 400,
        body: #"{"message":"old","error_code":"sequence_number_too_old"}"#
    )

    private static func url(_ string: String) -> URL { URL(string: string)! }

    private static let aptos: SubmissionCase = {
        let (unsigned, signature) = (Data([1, 2]), Data([3]))
        let offline = AptosClient(endpoint: url("http://localhost"), indexerURL: nil, apiKey: nil)
        let hash = AptosClient.transactionHash(of: unsigned + signature)
        let pending = #"{"hash":"\#(hash)","type":"pending_transaction"}"#

        return SubmissionCase(
            name: "Aptos",
            identifier: hash,
            accepted: fixed(status: 202, pending),
            // The refusal alone proves nothing, so the client looks the hash up.
            duplicate: { request in
                request.method == "GET" ? TestReply(body: pending) : usedSequenceNumber
            },
            rejected: fixed(status: 400, #"{"message":"bad","error_code":"vm_error","vm_error_code":1}"#),
            broadcast: { url throws(BroadcastError) in
                try await AptosClient(endpoint: url, indexerURL: nil, apiKey: nil)
                    .broadcast(transaction: unsigned, signature: signature)
            },
            offlineIdentifier: { try offline.identifier(transaction: unsigned, signature: signature) }
        )
    }()

    private static let cardano: SubmissionCase = {
        // No inputs or outputs and no fee.
        let signed = Data([0x84, 0xA3, 0x00, 0x80, 0x01, 0x80, 0x02, 0x00, 0xA0, 0xF5, 0xF6])
        let offline = CardanoClient(endpoint: url("http://localhost"), projectId: nil)
        let hash = try! cardanoTransactionHash(transaction: signed).bareHex

        return SubmissionCase(
            name: "Cardano",
            identifier: hash,
            accepted: fixed(#""\#(hash)""#),
            duplicate: fixed(status: 400, "Transaction already submitted"),
            rejected: fixed(status: 400, "FeeTooSmallUTxO"),
            broadcast: { url throws(BroadcastError) in
                try await CardanoClient(endpoint: url, projectId: "key")
                    .broadcast(transaction: Data(), signature: signed)
            },
            offlineIdentifier: { try offline.identifier(transaction: Data(), signature: signed) }
        )
    }()

    private static let esplora: SubmissionCase = {
        // One zero-filled input and one output of nothing.
        let hex = "0100000001" + String(repeating: "00", count: 32) + "ffffffff00ffffffff01"
            + String(repeating: "00", count: 8) + "0000000000"
        let raw = try! Data(hexString: hex)
        let offline = BitcoinClient(esploraEndpoint: url("http://localhost"))
        let txid = try! bitcoinDecodeTransaction(raw: raw).txid

        return SubmissionCase(
            name: "Esplora",
            identifier: txid,
            accepted: fixed(txid),
            duplicate: fixed(status: 400, "txn-already-known"),
            rejected: fixed(status: 400, "bad-txns-inputs-missingorspent"),
            broadcast: { url throws(BroadcastError) in
                try await BitcoinClient(esploraEndpoint: url).broadcast(transaction: Data(), signature: raw)
            },
            offlineIdentifier: { try offline.identifier(transaction: Data(), signature: raw) }
        )
    }()

    private static let ethereum = SubmissionCase(
        name: "Ethereum",
        identifier: EthereumABI.keccak256(Data([1, 2, 3])).hexEncoded,
        accepted: { .rpcResult(#""0x1""#, to: $0) },
        duplicate: { .rpcError(code: -32000, message: "already known", to: $0) },
        rejected: { .rpcError(code: -32000, message: "nonce too low", to: $0) },
        broadcast: { url throws(BroadcastError) in
            try await EthereumRPCClient(endpoint: url).broadcast(Data([1, 2, 3]))
        },
        offlineIdentifier: { EthereumRPCClient.identifier(of: Data([1, 2, 3])) }
    )

    private static let solana: SubmissionCase = {
        let signature = Data(repeating: 0xAB, count: 64)
        // The shortest message: a header, the payer, a blockhash and no instructions.
        let message = Data([1, 0, 0, 1]) + Data(repeating: 1, count: 32) + Data(repeating: 9, count: 32) + Data([0])
        let signed = Data([1]) + signature + message

        return SubmissionCase(
            name: "Solana",
            identifier: Base58.encode(signature),
            accepted: { .rpcResult(#""sig""#, to: $0) },
            duplicate: { .rpcError(code: -32002, message: "This transaction has already been processed", to: $0) },
            rejected: { .rpcError(code: -32002, message: "Blockhash not found", to: $0) },
            broadcast: { url throws(BroadcastError) in
                try await SolanaRPCClient(endpoint: url).sendTransaction(signed)
            },
            offlineIdentifier: { try SolanaRPCClient.identifier(of: signed) }
        )
    }()

    private static let ton = SubmissionCase(
        name: "TON",
        identifier: "normalized-hash",
        accepted: fixed(#"{"ok":true,"result":{}}"#),
        duplicate: nil,
        rejected: fixed(#"{"ok":false,"code":400,"error":"bad seqno"}"#),
        throttlingIsRefusal: true,
        broadcast: { url throws(BroadcastError) in
            try await TonClient(network: .testnet, transport: RedirectedTransport(server: url))
                .submit(Data([1]), normalizedHash: "normalized-hash")
        },
        offlineIdentifier: { "normalized-hash" }
    )

    private static let tron: SubmissionCase = {
        let transaction = Data(#"{"raw_data_hex":"00"}"#.utf8)
        let signature = Data(repeating: 0xAB, count: 65)
        let offline = TronClient(endpoint: url("http://localhost"))

        return SubmissionCase(
            name: "Tron",
            // SHA-256 of a zero byte.
            identifier: "6e340b9cffb37a989ca544e6bb780a2c78901d3fb33738768511a30617afa01d",
            accepted: fixed(#"{"result":true,"txid":"00"}"#),
            duplicate: fixed(#"{"result":false,"code":"DUP_TRANSACTION_ERROR","message":"647570"}"#),
            rejected: fixed(#"{"result":false,"code":"CONTRACT_VALIDATE_ERROR","message":"626164"}"#),
            broadcast: { url throws(BroadcastError) in
                try await TronClient(endpoint: url).broadcast(transaction: transaction, signature: signature)
            },
            offlineIdentifier: { try offline.identifier(transaction: transaction, signature: signature) }
        )
    }()
}

// swiftlint:enable force_try

/// toncenter's transport, sending to `server` instead.
private struct RedirectedTransport: TonTransport {
    let server: URL
    private let base = TonCenterTransport(apiKey: nil, session: nil)

    init(server: URL) {
        self.server = server
    }

    func get(_ url: URL) async throws -> Data {
        try await base.get(server.appending(path: url.lastPathComponent))
    }

    func post(_ url: URL, body: Data) async throws -> Data {
        try await base.post(server.appending(path: url.lastPathComponent), body: body)
    }

    func submit(_ url: URL, body: Data, log: AttemptLog) async throws -> Data {
        try await base.submit(server.appending(path: url.lastPathComponent), body: body, log: log)
    }
}

@Suite(.timeLimit(.minutes(2)))
struct SubmissionTests {
    /// Broadcasts against a server that gives `replies` in order, repeating the last. `attempts` leaves out lookups.
    private func broadcast(
        _ chain: SubmissionCase,
        replies: [SubmissionCase.Reply]
    ) async throws -> (identifier: String?, error: BroadcastError?, attempts: [LogEntry]) {
        let calls = CallLog()

        return try await withServer(handler: { request in
            replies[min(calls.record(), replies.count) - 1](request)
        }, body: { fixture in
            do {
                let identifier = try await fixture.run { try await chain.broadcast(fixture.url) }
                return (identifier, nil, await fixture.server.log.filter { $0.method == "POST" })
            } catch {
                let attempts = await fixture.server.log.filter { $0.method == "POST" }
                return (nil, try #require(error as? BroadcastError), attempts)
            }
        })
    }

    @Test(arguments: SubmissionCase.all)
    func anAcceptedTransactionReturnsTheIdentifierKnownBeforeSending(chain: SubmissionCase) async throws {
        let outcome = try await broadcast(chain, replies: [chain.accepted])

        #expect(outcome.identifier == chain.identifier)
        #expect(try chain.offlineIdentifier() == chain.identifier)
        #expect(outcome.attempts.map(\.priority) == ["critical"])
    }

    /// A proxy or a sign-in page also answers with HTTP 200.
    @Test(arguments: SubmissionCase.all)
    func anUnreadableReplyLeavesTheOutcomeUnknown(chain: SubmissionCase) async throws {
        let page = TestReply(headers: ["Content-Type": "text/html"], body: "<html><title>Sign in</title></html>")

        for reply in [page, TestReply(body: "")] {
            let outcome = try await broadcast(chain, replies: [{ _ in reply }])

            #expect(outcome.error?.unknownIdentifier == chain.identifier)
            #expect(outcome.attempts.count == 1)
        }
    }

    @Test(arguments: [
        ("Aptos", #"{"hash":"0x01"}"#), ("Aptos", #"{"message":"ok"}"#), ("Cardano", #""01""#),
        ("Cardano", #"{"error":"x"}"#), ("Esplora", "01")
    ])
    func aReplyNamingAnotherTransactionLeavesTheOutcomeUnknown(name: String, body: String) async throws {
        let chain = try #require(SubmissionCase.all.first { $0.name == name })
        let outcome = try await broadcast(chain, replies: [{ _ in TestReply(body: body) }])

        #expect(outcome.error?.unknownIdentifier == chain.identifier)
    }

    /// Another transaction of the account may have used the sequence number.
    @Test(arguments: [false, true])
    func anAptosTransactionTheNodeDoesNotKnowWasNotAccepted(isAfterALostReply: Bool) async throws {
        let chain = try #require(SubmissionCase.all.first { $0.name == "Aptos" })
        let refusal: SubmissionCase.Reply = { request in
            request.method == "GET" ? TestReply(status: 404, body: "{}") : SubmissionCase.usedSequenceNumber
        }

        let outcome = try await broadcast(
            chain,
            replies: isAfterALostReply ? [{ _ in .unavailable() }, refusal] : [refusal]
        )

        #expect(outcome.error?.isRejected == !isAfterALostReply)
        #expect(outcome.error?.unknownIdentifier == (isAfterALostReply ? chain.identifier : nil))
    }

    @Test func anAptosTransactionTheNodeAlreadyHasIsAccepted() async throws {
        let chain = try #require(SubmissionCase.all.first { $0.name == "Aptos" })
        let outcome = try await broadcast(chain, replies: [try #require(chain.duplicate)])

        #expect(outcome.identifier == chain.identifier)
        #expect(outcome.attempts.count == 1)
    }

    @Test(arguments: [false, true])
    func anAptosLookupNamingAnotherTransactionLeavesTheOutcomeUnknown(isAfterALostReply: Bool) async throws {
        let chain = try #require(SubmissionCase.all.first { $0.name == "Aptos" })
        let refusal: SubmissionCase.Reply = { request in
            request.method == "GET"
                ? TestReply(body: #"{"hash":"0x01","type":"user_transaction","success":true}"#)
                : SubmissionCase.usedSequenceNumber
        }

        let outcome = try await broadcast(
            chain,
            replies: isAfterALostReply ? [{ _ in .unavailable() }, refusal] : [refusal]
        )

        #expect(outcome.error?.unknownIdentifier == chain.identifier)
    }

    @Test func anAptosLookupThatFailsLeavesTheOutcomeUnknown() async throws {
        let chain = try #require(SubmissionCase.all.first { $0.name == "Aptos" })
        let outcome = try await broadcast(chain, replies: [{ request in
            request.method == "GET" ? TestReply(status: 500, body: "{}") : SubmissionCase.usedSequenceNumber
        }])

        #expect(outcome.error?.unknownIdentifier == chain.identifier)
    }

    @Test(arguments: SubmissionCase.all)
    func aRejectionOfTheOnlyAttemptIsDefinite(chain: SubmissionCase) async throws {
        let outcome = try await broadcast(chain, replies: [chain.rejected])

        #expect(outcome.error?.isRejected == true)
        #expect(outcome.attempts.count == 1)
    }

    @Test(arguments: SubmissionCase.replayedAfter503)
    func aDuplicateAfterALostReplyIsSuccess(chain: SubmissionCase) async throws {
        let duplicate = try #require(chain.duplicate)
        let outcome = try await broadcast(chain, replies: [{ _ in .unavailable() }, duplicate])

        #expect(outcome.identifier == chain.identifier)
        #expect(outcome.attempts.count == 2)
    }

    /// For example "nonce too low" because the first attempt landed.
    @Test(arguments: SubmissionCase.replayedAfter503)
    func aRejectionAfterALostReplyLeavesTheOutcomeUnknown(chain: SubmissionCase) async throws {
        let outcome = try await broadcast(chain, replies: [{ _ in .unavailable() }, chain.rejected])

        #expect(outcome.error?.unknownIdentifier == chain.identifier)
        #expect(outcome.attempts.count == 2)
    }

    @Test(arguments: SubmissionCase.replayedAfter503)
    func refusalsForQuotaAfterALostReplyLeaveTheOutcomeUnknown(chain: SubmissionCase) async throws {
        let outcome = try await broadcast(chain, replies: [{ _ in .unavailable() }, { _ in .throttled() }])

        #expect(outcome.error?.unknownIdentifier == chain.identifier)
        #expect(outcome.attempts.count == 4)
    }

    /// The retry would have to wait longer than the 60 seconds a caller waits.
    @Test(arguments: SubmissionCase.replayedAfter503)
    func givingUpBeforeARetryLeavesTheOutcomeUnknown(chain: SubmissionCase) async throws {
        let outcome = try await broadcast(chain, replies: [{ _ in .unavailable(retryAfter: 3600) }])

        #expect(outcome.error?.unknownIdentifier == chain.identifier)
        #expect(outcome.attempts.count == 1)
    }

    @Test func aTonMessageIsNotSentAgainAfterALostReply() async throws {
        let chain = try #require(SubmissionCase.all.first { $0.name == "TON" })
        let outcome = try await broadcast(chain, replies: [{ _ in .unavailable() }])

        #expect(outcome.error?.unknownIdentifier == chain.identifier)
        #expect(outcome.attempts.count == 1)
    }

    @Test(arguments: SubmissionCase.all)
    func aDroppedConnectionLeavesTheOutcomeUnknownWithoutARetry(chain: SubmissionCase) async throws {
        let outcome = try await broadcast(chain, replies: [{ _ in .dropped }])

        #expect(outcome.error?.unknownIdentifier == chain.identifier)
        #expect(outcome.attempts.count == 1)
    }

    /// A proxy may answer 429 after passing the request on, unless the provider says it doesn't.
    @Test(arguments: SubmissionCase.all)
    func aQuotaRefusalIsDefiniteOnlyWhereDocumented(chain: SubmissionCase) async throws {
        let outcome = try await broadcast(chain, replies: [{ _ in .throttled() }])

        #expect(outcome.error?.isRejected == chain.throttlingIsRefusal)
        #expect(outcome.error?.unknownIdentifier == (chain.throttlingIsRefusal ? nil : chain.identifier))
        #expect(outcome.error?.isQuotaExceeded == true)
    }

    @Test(arguments: SubmissionCase.all)
    func cancellingARunningAttemptLeavesTheOutcomeUnknown(chain: SubmissionCase) async throws {
        let calls = CallLog()

        try await withServer(handler: { request in
            calls.record()
            return chain.accepted(request).delayed(by: .seconds(30))
        }, body: { fixture in
            let task = Task { try await fixture.run { try await chain.broadcast(fixture.url) } }

            while calls.calls.isEmpty {
                try await Task.sleep(for: .milliseconds(5))
            }

            task.cancel()
            let error = await broadcastFailure { try await task.value }

            #expect(error?.unknownIdentifier == chain.identifier)
            #expect(calls.calls.count == 1)
        })
    }

    /// Waits the 60 seconds a caller waits.
    @Test(arguments: SubmissionCase.all)
    func aTransactionThatWaitsOutAPauseWasNotSent(chain: SubmissionCase) async throws {
        try await withServer(handler: { _ in .throttled(retryAfter: 3600) }, body: { fixture in
            // Pauses the server for an hour, for both kinds of requests.
            for endpoint in [KnownEndpoints.jsonRPC(fixture.url), KnownEndpoints.rest(fixture.url)] {
                _ = try? await fixture.channel.send(URLRequest(url: fixture.url), to: endpoint, replay: .never)
            }

            let error = await broadcastFailure { try await fixture.run { try await chain.broadcast(fixture.url) } }

            #expect(error?.isNotSent == true)
            #expect(error?.isQuotaExceeded == true)
            #expect(await fixture.server.log.count == 2)
        })
    }

    @Test(arguments: SubmissionCase.all)
    func aTransactionCancelledBeforeSendingWasNotSent(chain: SubmissionCase) async throws {
        try await withServer(handler: { chain.accepted($0) }, body: { fixture in
            let task = Task {
                // Cancelled before it starts.
                while !Task.isCancelled {
                    await Task.yield()
                }

                return try await fixture.run { try await chain.broadcast(fixture.url) }
            }

            task.cancel()
            let error = await broadcastFailure { try await task.value }

            #expect(error?.isNotSent == true)
            #expect(error?.underlying is CancellationError)
            #expect(await fixture.server.log.isEmpty)
        })
    }
}
