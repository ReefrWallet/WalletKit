// Tests for SolanaRPCClient.transactionOutcome(signature:recentBlockhash:).

import Foundation
import Testing
@testable import WalletKit

struct SolanaTransactionOutcomeTests {
    private let blockhash = Data(repeating: 7, count: 32)
    private let endpoint = URL(string: "https://example.com/rpc")!

    private func response(_ result: String) -> StubURLProtocol.StubResponse {
        .success(body: Data(#"{"jsonrpc":"2.0","id":1,"result":\#(result)}"#.utf8))
    }

    @Test func failedTransactionReportsErrorAndLogs() async throws {
        let stub = StubURLProtocol.makeSession(response: response(
            #"{"meta":{"err":{"InstructionError":[7,{"Custom":6004}]},"logMessages":["a","b"]}}"#
        ))
        let client = SolanaRPCClient(endpoint: endpoint, session: stub.urlSession)

        let outcome = try await client.transactionOutcome(signature: "sig", recentBlockhash: blockhash)

        #expect(outcome == .failed(error: #"{"InstructionError":[7,{"Custom":6004}]}"#, logs: ["a", "b"]))
    }

    @Test func missingTransactionChecksBlockhash() async throws {
        let stub = StubURLProtocol.makeSession(responseSequence: [
            response("null"),
            response(#"{"context":{"slot":1},"value":false}"#)
        ])
        let client = SolanaRPCClient(endpoint: endpoint, session: stub.urlSession)

        let outcome = try await client.transactionOutcome(signature: "sig", recentBlockhash: blockhash)

        #expect(outcome == .notFound(blockhashValid: false))
    }

    @Test func successfulTransaction() async throws {
        let stub = StubURLProtocol.makeSession(response: response(#"{"meta":{"err":null,"logMessages":[]}}"#))
        let client = SolanaRPCClient(endpoint: endpoint, session: stub.urlSession)

        let outcome = try await client.transactionOutcome(signature: "sig", recentBlockhash: blockhash)

        #expect(outcome == .succeeded)
    }
}
