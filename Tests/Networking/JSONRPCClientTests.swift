// Tests for Sources/Static/Networking/JSONRPCClient.swift: the JSON-RPC 2.0
// envelope encode/decode, plus every ``BlockchainClientError`` case it can
// throw. Uses StubURLProtocol so these exercise the real `URLSession`
// pipeline without a real network call.

import Foundation
import RequestPool
import Testing
@testable import WalletKit

struct JSONRPCClientTests {
    private let endpoint = URL(string: "https://example.com/rpc")!

    private func makeClient(_ stub: StubURLProtocol.Session) -> JSONRPCClient {
        JSONRPCClient(endpoint: endpoint, session: stub.urlSession)
    }

    @Test func callDecodesTheResultOnSuccess() async throws {
        let stub = StubURLProtocol.makeSession(
            response: .success(body: Data(#"{"jsonrpc":"2.0","id":1,"result":"0x2a"}"#.utf8))
        )

        let result: String = try await makeClient(stub).call(method: "eth_blockNumber", params: [String]())
        #expect(result == "0x2a")
    }

    @Test func callSendsAWellFormedJSONRPCEnvelope() async throws {
        let stub = StubURLProtocol.makeSession(
            response: .success(body: Data(#"{"jsonrpc":"2.0","id":1,"result":"ok"}"#.utf8))
        )

        let _: String = try await makeClient(stub).call(method: "eth_getBalance", params: ["0xabc", "latest"])

        let request = try #require(stub.capturedRequest)
        #expect(request.httpMethod == "POST")
        #expect(request.url == endpoint)
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")

        let body = try #require(stub.capturedBody)
        let envelope = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(envelope["jsonrpc"] as? String == "2.0")
        #expect(envelope["id"] as? Int == 1)
        #expect(envelope["method"] as? String == "eth_getBalance")
        #expect(envelope["params"] as? [String] == ["0xabc", "latest"])
    }

    @Test func callThrowsRPCErrorOnAnErrorResponse() async throws {
        let body = #"{"jsonrpc":"2.0","id":1,"error":{"code":-32000,"message":"boom"}}"#
        let client = makeClient(StubURLProtocol.makeSession(response: .success(body: Data(body.utf8))))

        do {
            let _: String = try await client.call(method: "eth_call", params: [String]())
            Issue.record("expected call(method:params:) to throw")
        } catch let error as BlockchainClientError {
            #expect(error == .rpcError(code: -32000, message: "boom"))
        }
    }

    @Test func callThrowsInvalidResponseOnANon2xxHTTPStatus() async throws {
        let stub = StubURLProtocol.makeSession(response: .success(statusCode: 500, body: Data()))
        let client = makeClient(stub)

        await #expect(throws: BlockchainClientError.self) {
            let _: String = try await client.call(method: "eth_call", params: [String]())
        }
    }

    @Test func callThrowsInvalidResponseWhenNeitherResultNorErrorArePresent() async throws {
        let stub = StubURLProtocol.makeSession(response: .success(body: Data(#"{"jsonrpc":"2.0","id":1}"#.utf8)))
        let client = makeClient(stub)

        do {
            let _: String = try await client.call(method: "eth_call", params: [String]())
            Issue.record("expected call(method:params:) to throw")
        } catch let error as BlockchainClientError {
            guard case .invalidResponse = error else {
                Issue.record("expected .invalidResponse, got \(error)")
                return
            }
        }
    }

    @Test func aServerErrorKeepsItsStatusApartFromARejection() async throws {
        let stub = StubURLProtocol.makeSession(response: .success(statusCode: 500, body: Data()))

        do {
            let _: String = try await makeClient(stub).call(method: "eth_call", params: [String]())
            Issue.record("expected call(method:params:) to throw")
        } catch let error as BlockchainClientError {
            #expect(error == .serverError(status: 500))
        }
    }

    @Test func callThrowsDecodingFailedWhenResultDoesNotMatchTheExpectedType() async throws {
        let stub = StubURLProtocol.makeSession(
            response: .success(body: Data(#"{"jsonrpc":"2.0","id":1,"result":42}"#.utf8))
        )

        let client = makeClient(stub)

        do {
            let _: String = try await client.call(method: "eth_call", params: [String]())
            Issue.record("expected call(method:params:) to throw")
        } catch let error as BlockchainClientError {
            guard case .decodingFailed = error else {
                Issue.record("expected .decodingFailed, got \(error)")
                return
            }
        }
    }

    @Test func callThrowsTransportErrorOnATransportFailure() async throws {
        let stub = StubURLProtocol.makeSession(response: .failure(.notConnectedToInternet))
        let client = makeClient(stub)

        do {
            let _: String = try await client.call(method: "eth_call", params: [String]())
            Issue.record("expected call(method:params:) to throw")
        } catch let error as BlockchainClientError {
            guard case .transportError = error else {
                Issue.record("expected .transportError, got \(error)")
                return
            }
        }
    }

    // MARK: - Quota feedback

    /// Runs `body` against its own origin and pool, so a refusal slows nothing else.
    private func isolated<Value>(
        replying reply: String,
        body: (JSONRPCClient) async throws -> Value
    ) async throws -> (value: Value, status: RequestStatus) {
        let stub = StubURLProtocol.makeSession(response: .success(body: Data(reply.utf8)))
        let client = JSONRPCClient(endpoint: endpoint, session: stub.urlSession)
        let channel = RequestPool(storage: .none).channel("test")
        let value = try await channel.run("test", priority: .standard) { try await body(client) }
        return (value, channel.status)
    }

    @Test func anEthGetLogsResultCapIsNotQuota() async throws {
        let message = "query returned more than 10000 results"
        let reply = #"{"id":1,"error":{"code":-32005,"message":"\#(message)"}}"#

        let (error, status) = try await isolated(replying: reply) { client in
            await #expect(throws: BlockchainClientError.self) {
                let _: String = try await client.call(method: "eth_getLogs", params: [String]())
            }
        }

        #expect(error == .rpcError(code: -32005, message: message))
        #expect(status.limits.isEmpty)
    }

    @Test func aBatchWithAQuotaErrorKeepsItsOtherResultsAndSlowsTheNode() async throws {
        let reply = #"[{"id":1,"result":"0x1"},{"id":2,"error":{"code":429,"message":"too many requests"}}]"#

        let (results, status) = try await isolated(replying: reply) { client in
            let results: [Result<String, any Error>] = try await client.callBatch(
                method: "eth_call",
                params: ["a", "b"]
            )

            return results
        }

        #expect(try results[0].answer() == "0x1")
        #expect(throws: BlockchainClientError.self) { try results[1].answer() }
        #expect(results[1].value == nil)
        #expect(!status.limits.isEmpty)
    }

    @Test func aBatchItemTheNodeRejectedHasNoAnswer() async throws {
        let reply = #"[{"id":1,"error":{"code":3,"message":"execution reverted"}},{"id":2,"result":7}]"#

        let (results, _) = try await isolated(replying: reply) { client in
            let results: [Result<String, any Error>] = try await client.callBatch(
                method: "eth_call",
                params: ["a", "b"]
            )

            return results
        }

        #expect(try results.map { try $0.answer() } == [nil, nil])
    }
}
