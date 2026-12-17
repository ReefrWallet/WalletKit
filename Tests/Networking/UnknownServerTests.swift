import Foundation
import RequestPool
import RequestPoolTestServer
import Testing
@testable import WalletKit

/// A busy wallet on a node whose limit nobody knows, with the pool's defaults and real time.
@Suite(.timeLimit(.minutes(4)))
struct UnknownServerTests {
    private enum Outcome: Sendable {
        case failed(String)
        case interrupted
        case notSent
        case succeeded
    }

    /// Five requests a second go out to a node that allows five. After its first refusals the pool starts over at
    /// one per second, so a queue builds up and some callers reach their 60-second limit.
    @Test func requestsThatTimeOutInTheQueueWereNeverSent() async throws {
        let limit = TestServer.Limit(perSecond: 5, burst: 5, refusal: .throttled())
        let total = 250

        try await withServer(limits: [limit], handler: { .rpcResult(#""0x1""#, to: $0) }, body: { fixture in
            let outcomes = try await fixture.run {
                await withTaskGroup(of: (String, Outcome).self) { group in
                    for index in 0 ..< total {
                        // A burst that gets the first refusal, then a steady 5 per second.
                        let delay = Duration.milliseconds(max(0, index - 10) * 200)
                        // Its own path names each request in the server's log. Limits are per origin.
                        let path = "/request-\(index)"
                        let client = EthereumRPCClient(endpoint: fixture.url.appending(path: path))

                        group.addTask {
                            try? await Task.sleep(for: delay)
                            return (path, await outcome(of: client))
                        }
                    }

                    return await group.reduce(into: [String: Outcome]()) { $0[$1.0] = $1.1 }
                }
            }

            let log = await fixture.server.log
            let sent = Set(log.map(\.path))
            let notSent = Set(outcomes.filter { if case .notSent = $0.value { true } else { false } }.keys)
            let failures = outcomes.compactMap { if case let .failed(error) = $0.value { error } else { nil } }

            #expect(outcomes.count == total)
            #expect(failures.isEmpty)
            #expect(!log.filter(\.isRefused).isEmpty)
            // Otherwise the test shows nothing.
            #expect(!notSent.isEmpty)
            // Every request that says it wasn't sent has no attempt in the log, and every other one has.
            #expect(notSent == Set(outcomes.keys).subtracting(sent))
        })
    }

    private func outcome(of client: EthereumRPCClient) async -> Outcome {
        do {
            _ = try await client.request(method: "eth_blockNumber", params: Data("[]".utf8))
            return .succeeded
        } catch BlockchainClientError.notSent {
            return .notSent
        } catch BlockchainClientError.interrupted {
            return .interrupted
        } catch {
            return .failed("\(error)")
        }
    }
}
