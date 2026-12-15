// Tests for Sources/WalletKit/Blockchains/Bitcoin/EsploraClient.swift. Uses
// `StubURLProtocol` exactly like `JSONRPCClientTests`/`EthereumRPCClientTests`
// — exercises the real `URLSession` pipeline without a real network call.

import Foundation
import Testing
@testable import WalletKit
import WalletKitRust

struct EsploraClientTests {
    /// A minimal, syntactically valid (if semantically meaningless)
    /// non-SegWit raw transaction — one zero-filled input, one zero-value
    /// output — built programmatically rather than as a long hand-counted
    /// hex literal.
    private var minimalRawTransactionHex: String {
        "01000000" // version
            + "01" // input count
            + String(repeating: "00", count: 32) // prevout txid
            + "ffffffff" // prevout vout
            + "00" // scriptSig length
            + "ffffffff" // sequence
            + "01" // output count
            + String(repeating: "00", count: 8) // value
            + "00" // scriptPubkey length
            + "00000000" // locktime
    }

    private func makeClient(_ stub: StubURLProtocol.Session) -> EsploraClient {
        EsploraClient(endpoint: URL(string: "https://example.com")!, session: stub.urlSession)
    }

    @Test func addressStatsDecodesSnakeCaseFieldsViaExplicitCodingKeys() async throws {
        let body = """
        {"chain_stats":{"funded_txo_sum":500,"spent_txo_sum":200},
        "mempool_stats":{"funded_txo_sum":0,"spent_txo_sum":0}}
        """
        let stub = StubURLProtocol.makeSession(response: .success(body: Data(body.utf8)))

        let stats = try await makeClient(stub).addressStats("bc1qsomeaddress")
        #expect(stats.chainStats.fundedTxoSum == 500)
        #expect(stats.chainStats.spentTxoSum == 200)

        let request = try #require(stub.capturedRequest)
        #expect(request.url?.path == "/address/bc1qsomeaddress")
    }

    @Test func tipHeightParsesThePlainTextResponse() async throws {
        let stub = StubURLProtocol.makeSession(response: .success(body: Data("871234".utf8)))
        let height = try await makeClient(stub).tipHeight()
        #expect(height == 871_234)
    }

    @Test func tipHeightThrowsDecodingFailedOnMalformedText() async throws {
        let stub = StubURLProtocol.makeSession(response: .success(body: Data("not-a-number".utf8)))

        do {
            _ = try await makeClient(stub).tipHeight()
            Issue.record("expected tipHeight() to throw")
        } catch let error as BlockchainClientError {
            guard case .decodingFailed = error else {
                Issue.record("expected .decodingFailed, got \(error)")
                return
            }
        }
    }

    @Test func rawTransactionDecodesHexPlainTextIntoData() async throws {
        let stub = StubURLProtocol.makeSession(response: .success(body: Data("deadbeef".utf8)))
        let data = try await makeClient(stub).rawTransaction("sometxid")
        #expect(data == Data([0xDE, 0xAD, 0xBE, 0xEF]))
    }

    private func broadcast(_ stub: StubURLProtocol.Session) async throws(BroadcastError) -> String {
        let client = BitcoinClient(esploraEndpoint: URL(string: "https://example.com")!, session: stub.urlSession)
        let raw = try preparingBroadcast { try Data(hexString: minimalRawTransactionHex) }
        return try await client.broadcast(transaction: Data(), signature: raw)
    }

    private func txid() throws -> String {
        try bitcoinDecodeTransaction(raw: Data(hexString: minimalRawTransactionHex)).txid
    }

    @Test func broadcastPostsTheRawHexAndReturnsItsOwnTxid() async throws {
        let stub = StubURLProtocol.makeSession(response: .success(body: Data("abc123txid".utf8)))

        #expect(try await broadcast(stub) == txid())
        #expect(stub.capturedBody == Data(minimalRawTransactionHex.utf8))
        #expect(stub.capturedRequest?.httpMethod == "POST")
        #expect(stub.capturedRequest?.url?.path == "/tx")
    }

    @Test func broadcastReportsAGenuineRejection() async throws {
        let reason = "bad-txns-inputs-missingorspent"
        let stub = StubURLProtocol.makeSession(response: .success(statusCode: 400, body: Data(reason.utf8)))
        let error = await #expect(throws: BroadcastError.self) { try await broadcast(stub) }

        guard case let .rejected(reported)? = error else {
            Issue.record("expected .rejected, got \(String(describing: error))")
            return
        }

        #expect(reported as? BlockchainClientError == .invalidResponse(reason: "HTTP 400: \(reason)"))
    }

    /// A retry after HTTP 429 or 503 can be told that the first attempt landed.
    @Test func broadcastOfAKnownTransactionSucceeds() async throws {
        let stub = StubURLProtocol.makeSession(
            response: .success(statusCode: 400, body: Data("txn-already-known".utf8))
        )

        #expect(try await broadcast(stub) == txid())
    }
}
