import Foundation
import RequestPool
import Testing
@testable import WalletKit

struct KnownEndpointsTests {
    private let mainnet = URL(string: "https://cardano-mainnet.blockfrost.io/api/v0")!
    private let preprod = URL(string: "https://cardano-preprod.blockfrost.io/api/v0")!
    private let toncenter = URL(string: "https://toncenter.com/api/v2/sendBoc")!

    private func reply(_ status: Int, _ body: String = "") -> QuotaReply {
        let response = HTTPURLResponse(url: mainnet, statusCode: status, httpVersion: nil, headerFields: nil)!
        return .http(HTTPReply(data: Data(body.utf8), response: response))
    }

    @Test func blockfrostNetworksShareTheAddressQuotaButNotTheProjects() {
        let first = KnownEndpoints.blockfrost(mainnet, projectId: "first")
        let second = KnownEndpoints.blockfrost(preprod, projectId: "second")

        #expect(first.rateScope == second.rateScope)
        #expect(first.periodScopes[0].id != second.periodScopes[0].id)
        #expect(first.periodScopes[1].id == second.periodScopes[1].id)
    }

    @Test func blockfrostsDailyLimitPausesTheProjectUntilMidnight() throws {
        let endpoint = KnownEndpoints.blockfrost(mainnet, projectId: "key")
        let signal = try #require(endpoint.signal(for: reply(402)))

        guard case let .at(date) = signal.end else {
            Issue.record("expected a time, got \(signal.end)")
            return
        }

        #expect(signal.scope == endpoint.periodScopes[0].id)
        #expect(signal.window == .period)
        #expect(date.timeIntervalSince1970.truncatingRemainder(dividingBy: 86_400) == 0)
        #expect((0 ... 86_400).contains(date.timeIntervalSinceNow))
    }

    @Test func blockfrostsBanPausesEveryProjectForAnUnknownTime() {
        let endpoint = KnownEndpoints.blockfrost(mainnet, projectId: "key")

        #expect(endpoint.signal(for: reply(418)) == .period(endpoint.periodScopes[1].id))
        #expect(endpoint.signal(for: reply(429)) == .rate(endpoint.rateScope.id))
        // The mempool is full: no quota of this app's.
        #expect(endpoint.signal(for: reply(425)) == nil)
    }

    @Test func aCustomCardanoServerHasNoKnownQuota() throws {
        let url = try #require(URL(string: "https://blockfrost.example.com/api/v0"))
        let endpoint = KnownEndpoints.blockfrost(url, projectId: "key")

        #expect(!KnownEndpoints.isBlockfrost(url))
        #expect(endpoint.signal(for: reply(402)) == nil)
        #expect(endpoint.signal(for: reply(418)) == nil)
    }

    @Test func midnightIsTheNextOneEvenAtMidnight() {
        let midnight = Date(timeIntervalSince1970: 86_400 * 20_000)

        #expect(KnownEndpoints.nextUTCMidnight(after: midnight) == midnight.addingTimeInterval(86_400))
        #expect(KnownEndpoints.nextUTCMidnight(after: midnight.addingTimeInterval(-1)) == midnight)
    }

    @Test func toncenterRefusesInsideASuccessfulReply() {
        let endpoint = KnownEndpoints.toncenter(toncenter, key: nil)
        let refusal = #"{"ok":false,"result":"Ratelimit exceed","code":429}"#

        #expect(endpoint.signal(for: reply(200, refusal)) == .rate(endpoint.rateScope.id))
        #expect(endpoint.signal(for: reply(429)) == .rate(endpoint.rateScope.id))
        #expect(endpoint.signal(for: reply(200, #"{"ok":false,"error":"x","code":500}"#)) == nil)
        #expect(endpoint.signal(for: reply(200, #"{"ok":true,"result":{}}"#)) == nil)
    }

    @Test func onlyElectrumXsExcessiveResourceUsageReplyIsQuota() {
        let endpoint = KnownEndpoints.electrum(host: "example.com", port: 50002)

        func signal(_ code: Int, _ message: String) -> QuotaSignal? {
            endpoint.signal(for: .rpcError(JSONRPCError(code: code, message: message)))
        }

        #expect(signal(-101, "excessive resource usage") == .rate(endpoint.rateScope.id))
        #expect(signal(1, "excessive resource usage") == nil)
        #expect(signal(-101, "unknown method") == nil)
        #expect(signal(2, "server busy") == nil)
    }

    @Test func hyperliquidNodesStayUnderTheirDocumentedLimit() throws {
        let endpoint = KnownEndpoints.jsonRPC(try #require(URL(string: "https://rpc.hyperliquid.xyz/evm")))
        let other = KnownEndpoints.jsonRPC(try #require(URL(string: "https://example.com/rpc")))

        #expect(endpoint.rateScope.policy == .known(perSecond: 1.45, burst: 10, largestCost: 10, oversize: .split))
        #expect(other.rateScope.policy == .adaptive(largestCost: 20, oversize: .split))
    }

    /// A scope keeps the first policy it is used with. A gateway may serve both kinds of requests.
    @Test(arguments: [
        "https://api.trongrid.io/jsonrpc", "https://eth.blockscout.com/api/eth-rpc", "https://example.com/rpc",
        "https://rpc.hyperliquid.xyz/evm"
    ])
    func restAndJSONRPCShareAScopeOnlyWithTheSamePolicy(string: String) throws {
        let url = try #require(URL(string: string))
        let (rest, rpc) = (KnownEndpoints.rest(url).rateScope, KnownEndpoints.jsonRPC(url).rateScope)

        #expect(rest.id != rpc.id || rest.policy == rpc.policy)
        #expect(KnownEndpoints.restScope(of: url) == rest)
    }

    @Test func confirmedRatesApplyToEveryKindOfRequest() throws {
        let url = try #require(URL(string: "https://api.trongrid.io/jsonrpc"))

        #expect(KnownEndpoints.jsonRPC(url).rateScope == KnownEndpoints.rest(url).rateScope)
        #expect(KnownEndpoints.rest(url).rateScope.policy == .known(perSecond: 5, burst: 1, oversize: .split))
    }

    @Test func aBatchStillFitsAfterARESTRequestToTheSameServer() async throws {
        try await withServer(handler: { $0.rpcCallCount > 0 ? .rpcResult("1", to: $0) : .ok }, body: { fixture in
            let results: [Result<Int, any Error>] = try await fixture.run {
                _ = try await fixture.channel.send(URLRequest(url: fixture.url), to: KnownEndpoints.rest(fixture.url))
                return try await JSONRPCClient(endpoint: fixture.url).callBatch(method: "x", params: [1, 2, 3])
            }

            #expect(try results.map { try $0.answer() } == [1, 1, 1])
        })
    }

    @Test func keysAreNeverPartOfAScope() {
        let key = "secret-key"
        let endpoints = [
            KnownEndpoints.blockfrost(mainnet, projectId: key),
            KnownEndpoints.rest(mainnet, key: key),
            KnownEndpoints.toncenter(toncenter, key: key)
        ]

        for endpoint in endpoints {
            #expect(!"\(endpoint.id) \(endpoint.rateScope.id) \(endpoint.periodScopes.map(\.id))".contains(key))
        }
    }
}
