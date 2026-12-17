import BigInt
import Foundation
import RequestPoolTestServer
import Testing
@testable import WalletKit

// swiftlint:disable force_try
private let someAddress = try! EthereumAddress(rawBytes: Data(repeating: 0xAB, count: 20))
private let someOtherAddress = try! EthereumAddress(rawBytes: Data(repeating: 0xCD, count: 20))
// swiftlint:enable force_try

/// Left-pads `data` to one 32-byte ABI word.
private func word(_ data: Data) -> Data {
    Data(repeating: 0, count: 32 - data.count) + data
}

/// A 32-byte ABI word encoding `value` as an unsigned big-endian integer.
private func word(_ value: BigUInt) -> Data {
    word(value.serialize())
}

/// A 32-byte ABI word encoding `value` as a two's-complement signed integer
/// — computed independently of `EthereumABI.decodeInt256`, the same
/// "verify against an independent computation" principle the Sui address
/// tests use.
private func word(_ value: BigInt) -> Data {
    guard value.sign == .minus else {
        return word(value.magnitude)
    }

    return word((BigUInt(1) << 256) - value.magnitude)
}

/// A stub session that returns `result` as a successful JSON-RPC response.
private func stubbedResult(_ result: String) -> StubURLProtocol.Session {
    StubURLProtocol.makeSession(response: .success(body: Data(#"{"jsonrpc":"2.0","id":1,"result":"\#(result)"}"#.utf8)))
}

@Suite(.timeLimit(.minutes(1)))
struct EthereumRPCClientTests {
    private func makeClient(_ stub: StubURLProtocol.Session, chainId: UInt64 = 1) -> EthereumRPCClient {
        EthereumRPCClient(endpoint: URL(string: "https://example.com/rpc")!, chainId: chainId, session: stub.urlSession)
    }

    private func capturedEnvelope(_ stub: StubURLProtocol.Session) throws -> [String: Any] {
        let body = try #require(stub.capturedBody)
        return try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
    }

    @Test func initStoresTheGivenChainIdDefaultingToMainnet() {
        let stub = StubURLProtocol.makeSession(response: .success(body: Data()))
        #expect(makeClient(stub).chainId == 1)
        #expect(makeClient(stub, chainId: 11155111).chainId == 11155111)
    }

    // MARK: - nativeBalance

    @Test func nativeBalanceParsesTheQuantityHexResponse() async throws {
        let stub = stubbedResult("0x1a")
        #expect(try await makeClient(stub).nativeBalance(of: someAddress) == 26)
    }

    @Test func nativeBalanceAcceptsAnOddDigitCountQuantity() async throws {
        // "Quantity" hex (unlike "Data" hex) is minimal-digit, so an odd
        // count is valid, e.g. "0x1" for 1 wei.
        let stub = stubbedResult("0x1")
        #expect(try await makeClient(stub).nativeBalance(of: someAddress) == 1)
    }

    @Test func nativeBalanceOfZeroIsZero() async throws {
        let stub = stubbedResult("0x0")
        #expect(try await makeClient(stub).nativeBalance(of: someAddress) == 0)
    }

    @Test func nativeBalanceThrowsDecodingFailedForInvalidQuantityHex() async throws {
        let client = makeClient(stubbedResult("0xzz"))
        await #expect(throws: BlockchainClientError.self) {
            _ = try await client.nativeBalance(of: someAddress)
        }
    }

    @Test func nativeBalanceSendsEthGetBalanceWithTheAddressAndLatestTag() async throws {
        let stub = stubbedResult("0x0")
        _ = try await makeClient(stub).nativeBalance(of: someAddress)

        let envelope = try capturedEnvelope(stub)
        #expect(envelope["method"] as? String == "eth_getBalance")
        #expect(envelope["params"] as? [String] == [someAddress.string, "latest"])
    }

    // MARK: - call

    @Test func callSendsEthCallWithTheToAndDataObjectAndTheLatestTag() async throws {
        let stub = stubbedResult("0x")
        _ = try await makeClient(stub).call(to: someAddress, data: Data([0xDE, 0xAD]))

        let envelope = try capturedEnvelope(stub)
        #expect(envelope["method"] as? String == "eth_call")

        let params = try #require(envelope["params"] as? [Any])
        #expect(params.count == 2)
        #expect(params[1] as? String == "latest")

        let callObject = try #require(params[0] as? [String: Any])
        #expect(callObject["to"] as? String == someAddress.string)
        #expect(callObject["data"] as? String == "0xdead")
    }

    @Test func callReturnsTheDecodedRawReturnData() async throws {
        let stub = stubbedResult("0xdeadbeef")
        let result = try await makeClient(stub).call(to: someAddress, data: Data())
        #expect(result == Data([0xDE, 0xAD, 0xBE, 0xEF]))
    }

    // MARK: - erc20Balance

    @Test func erc20BalanceSendsTheBalanceOfSelectorAndOwnerWord() async throws {
        let stub = stubbedResult(word(BigUInt(0)).hexEncoded)
        _ = try await makeClient(stub).erc20Balance(token: someAddress, owner: someOtherAddress)

        let envelope = try capturedEnvelope(stub)
        let params = try #require(envelope["params"] as? [Any])
        let callObject = try #require(params[0] as? [String: Any])
        #expect(callObject["to"] as? String == someAddress.string)

        let expectedData = EthereumABI.encodeCall(
            selector: EthereumABI.selector("balanceOf(address)"),
            parameters: [.address(someOtherAddress)]
        )
        #expect(callObject["data"] as? String == expectedData.hexEncoded)
    }

    @Test func erc20BalanceDecodesTheReturnedWordAsAUInt256() async throws {
        let balance = BigUInt(123_456_789)
        let stub = stubbedResult(word(balance).hexEncoded)
        #expect(try await makeClient(stub).erc20Balance(token: someAddress, owner: someOtherAddress) == balance)
    }

    @Test func erc20BalanceThrowsDecodingFailedOnAnEmptyResponse() async throws {
        let client = makeClient(stubbedResult("0x"))
        await #expect(throws: BlockchainClientError.self) {
            _ = try await client.erc20Balance(token: someAddress, owner: someOtherAddress)
        }
    }

    // MARK: - erc20TokenInfo

    @Test func erc20TokenInfoFetchesUSDCsMetadataFromTheLiveMainnet() async throws {
        await withKnownIssue("requires network access to a live Ethereum mainnet RPC endpoint", isIntermittent: true) {
            let client = EthereumRPCClient(endpoint: URL(string: "https://ethereum-rpc.publicnode.com")!)
            let usdc = try EthereumAddress(string: "0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48")

            let info = try await client.erc20TokenInfo(token: usdc)
            #expect(info.name == "USD Coin")
            #expect(info.symbol == "USDC")
            #expect(info.decimals == 6)
        }
    }

    // MARK: - feeRates
    //
    // `feeRates()` fires three concurrent JSON-RPC calls
    // (eth_gasPrice, eth_maxPriorityFeePerGas, eth_getBlockByNumber) whose
    // return types differ — `StubURLProtocol` only holds one canned response
    // and cannot serve them with distinct values, so there are no hermetic
    // tests for the happy path here. The live mainnet test below exercises
    // the real request/response round trip instead; Anvil integration tests
    // in EthereumAnvilTests.swift cover the per-tx estimate leg (eth_estimateGas).

    @Test func feeRatesReturnsEIP1559FieldsFromTheLiveMainnet() async throws {
        await withKnownIssue("requires network access to a live Ethereum mainnet RPC endpoint", isIntermittent: true) {
            let client = EthereumRPCClient(endpoint: URL(string: "https://ethereum-rpc.publicnode.com")!)
            let rates = try await client.feeRates()

            #expect(rates.gasPrice > 0, "gasPrice should be positive on mainnet")
            #expect(
                rates.maxFeePerGas >= rates.maxPriorityFeePerGas,
                "maxFeePerGas (baseFee×2 + tip) should be ≥ tip alone"
            )
        }
    }

    // MARK: - request (raw passthrough)

    @Test func requestSendsTheGivenMethodAndParamsVerbatim() async throws {
        let stub = stubbedResult("0x1a")
        _ = try await makeClient(stub).request(method: "eth_blockNumber", params: Data("[]".utf8))

        let envelope = try capturedEnvelope(stub)
        #expect(envelope["method"] as? String == "eth_blockNumber")
        #expect(envelope["params"] as? [String] == [])
    }

    @Test func requestReturnsTheRawResultJSONVerbatim() async throws {
        let stub = stubbedResult("0x1a")
        let result = try await makeClient(stub).request(method: "eth_blockNumber", params: Data("[]".utf8))
        #expect(String(data: result, encoding: .utf8) == "\"0x1a\"")
    }

    @Test func requestReturnsRawNullWithoutThrowingWhenTheResultIsNull() async throws {
        let stub = StubURLProtocol.makeSession(
            response: .success(body: Data(#"{"jsonrpc":"2.0","id":1,"result":null}"#.utf8))
        )

        let result = try await makeClient(stub).request(method: "eth_getTransactionReceipt", params: Data("[]".utf8))
        #expect(String(data: result, encoding: .utf8) == "null")
    }

    @Test func requestThrowsRPCErrorWhenTheNodeReturnsAnError() async throws {
        let body = #"{"jsonrpc":"2.0","id":1,"error":{"code":-32601,"message":"method not found"}}"#
        let client = makeClient(StubURLProtocol.makeSession(response: .success(body: Data(body.utf8))))

        do {
            _ = try await client.request(method: "eth_madeUpMethod", params: Data("[]".utf8))
            Issue.record("expected request(method:params:) to throw")
        } catch let error as BlockchainClientError {
            #expect(error == .rpcError(code: -32601, message: "method not found"))
        }
    }

    // MARK: - broadcast

    @Test func broadcastSendsTheRawTransactionHexAndReturnsTheHash() async throws {
        let txHash = "0x" + String(repeating: "ab", count: 32)
        let stub = stubbedResult(txHash)

        let signedTransaction = Data([0x01, 0x02, 0x03])
        let result = try await makeClient(stub).broadcast(signedTransaction)
        #expect(result == EthereumABI.keccak256(signedTransaction).hexEncoded)

        let envelope = try capturedEnvelope(stub)
        #expect(envelope["method"] as? String == "eth_sendRawTransaction")
        #expect(envelope["params"] as? [String] == [signedTransaction.hexEncoded])
    }

    @Test func broadcastThrowsRPCErrorWhenTheNodeRejectsTheTransaction() async throws {
        let body = #"{"jsonrpc":"2.0","id":1,"error":{"code":-32000,"message":"nonce too low"}}"#
        let client = makeClient(StubURLProtocol.makeSession(response: .success(body: Data(body.utf8))))

        let error = await #expect(throws: BroadcastError.self) { try await client.broadcast(Data([0x01])) }

        guard case let .rejected(reason)? = error else {
            Issue.record("expected .rejected, got \(String(describing: error))")
            return
        }

        #expect(reason as? BlockchainClientError == .rpcError(code: -32000, message: "nonce too low"))
    }

    @Test func broadcastRecoversTheHashLocallyWhenTheNodeReportsAlreadyKnown() async throws {
        let body = #"{"jsonrpc":"2.0","id":1,"error":{"code":-32000,"message":"already known"}}"#
        let signedTransaction = Data([0x01, 0x02, 0x03])
        let client = makeClient(StubURLProtocol.makeSession(response: .success(body: Data(body.utf8))))

        let result = try await client.broadcast(signedTransaction)

        #expect(result == EthereumABI.keccak256(signedTransaction).hexEncoded)
    }

    // MARK: - erc20Allowances

    @Test func erc20AllowancesReadsOneMulticallAndMapsFailuresToNil() async throws {
        let first = Data(repeating: 0, count: 31) + Data([1])
            + word(BigUInt(64)) + word(BigUInt(32)) + word(BigUInt(7))
        let second = Data(repeating: 0, count: 32) + word(BigUInt(64)) + word(BigUInt(0))
        let aggregate = word(BigUInt(32)) + word(BigUInt(2))
            + word(BigUInt(64)) + word(BigUInt(192)) + first + second
        let stub = stubbedResult("0x" + aggregate.map { String(format: "%02x", $0) }.joined())

        let allowances = try await makeClient(stub).erc20Allowances(
            pairs: [(someAddress, someOtherAddress), (someOtherAddress, someAddress)],
            owner: someAddress
        )

        #expect(allowances == [7, nil])

        let body = try #require(stub.capturedBody.flatMap { String(data: $0, encoding: .utf8) })
        let selector = EthereumABI.selector("aggregate3((address,bool,bytes)[])")
            .map { String(format: "%02x", $0) }.joined()
        #expect(body.contains(selector))
    }

    @Test func erc20AllowancesOfNoPairsSendsNothing() async throws {
        let stub = stubbedResult("0x")

        let allowances = try await makeClient(stub).erc20Allowances(pairs: [], owner: someAddress)

        #expect(allowances.isEmpty)
        #expect(stub.capturedBody == nil)
    }

    // MARK: - Multicall fallbacks

    /// Reads that fall back to a JSON-RPC batch when Multicall3 fails.
    private static let multicallReads: [@Sendable (EthereumRPCClient) async throws -> Void] = [
        { _ = try await $0.erc20Balances(tokens: [someAddress, someOtherAddress], owner: someAddress) },
        { _ = try await $0.batchedCalls([(someAddress, Data()), (someOtherAddress, Data())], chunkSize: 10) }
    ]

    /// Runs read `index` and returns its error and the size of each request.
    private func multicallRead(
        _ index: Int,
        replying reply: @escaping @Sendable (TestRequest) -> TestReply,
        cancelling: Bool = false
    ) async throws -> (error: (any Error)?, calls: [String]) {
        let requests = CallLog()

        return try await withServer(handler: { request in
            requests.record("\(request.rpcCallCount)")
            return reply(request)
        }, body: { fixture in
            let task = Task {
                try await fixture.run { try await Self.multicallReads[index](EthereumRPCClient(endpoint: fixture.url)) }
            }

            while cancelling, requests.calls.isEmpty {
                try await Task.sleep(for: .milliseconds(5))
            }

            if cancelling {
                task.cancel()
            }

            do {
                try await task.value
                return (nil, requests.calls)
            } catch {
                return (error, requests.calls)
            }
        })
    }

    @Test(arguments: [0, 1])
    func aFailedMulticallFallsBackToABatch(read: Int) async throws {
        let outcome = try await multicallRead(read, replying: { request in
            request.rpcCallCount == 1
                ? .rpcError(code: 3, message: "execution reverted", to: request)
                : .rpcResult(#""0x""#, to: request)
        })

        #expect(outcome.error == nil)
        #expect(outcome.calls == ["1", "2"])
    }

    @Test(arguments: [0, 1])
    func aMulticallRefusedForQuotaIsNotFollowedByABatch(read: Int) async throws {
        let outcome = try await multicallRead(read, replying: { _ in .throttled() })

        #expect(outcome.error?.isQuotaExceeded == true)
        // The Multicall itself is retried.
        #expect(outcome.calls == ["1", "1", "1", "1"])
    }

    /// Fails the Multicall, then answers the batch with one balance of 7 and `error`.
    private static func partialBatch(error: String) -> @Sendable (TestRequest) -> TestReply {
        { request in
            guard
                request.rpcCallCount > 1,
                let calls = try? JSONSerialization.jsonObject(with: request.body) as? [[String: Any]]
            else {
                return .rpcError(code: 3, message: "execution reverted", to: request)
            }

            let ids = calls.map { "\($0["id"] ?? "null")" }
            return TestReply(body: """
            [{"jsonrpc":"2.0","id":\(ids[0]),"result":"0x7"},{"jsonrpc":"2.0","id":\(ids[1]),"error":\(error)}]
            """)
        }
    }

    /// Without the refused token the result would look complete.
    @Test(arguments: [0, 1])
    func aQuotaRefusalOfOneBatchItemIsReported(read: Int) async throws {
        let reply = Self.partialBatch(error: #"{"code":-32005,"message":"rate limit exceeded"}"#)
        let outcome = try await multicallRead(read, replying: reply)

        #expect(outcome.error?.isQuotaExceeded == true)
    }

    @Test func aTokenWhoseBalanceCallFailsIsLeftOut() async throws {
        let reply = Self.partialBatch(error: #"{"code":3,"message":"execution reverted"}"#)

        let balances = try await withServer(handler: reply, body: { fixture in
            try await fixture.run {
                try await EthereumRPCClient(endpoint: fixture.url)
                    .erc20Balances(tokens: [someAddress, someOtherAddress], owner: someAddress)
            }
        })

        #expect(balances == [someAddress.string: 7])
    }

    @Test(arguments: [0, 1])
    func aCancelledMulticallIsNotFollowedByABatch(read: Int) async throws {
        let outcome = try await multicallRead(
            read,
            replying: { TestReply.rpcResult(#""0x""#, to: $0).delayed(by: .seconds(30)) },
            cancelling: true
        )

        #expect(outcome.error is CancellationError)
        #expect(outcome.calls == ["1"])
    }

    // MARK: - erc20TokenInfos

    private func abiString(_ text: String) -> Data {
        let bytes = Data(text.utf8)
        let padded = bytes + Data(repeating: 0, count: (32 - bytes.count % 32) % 32)

        return word(BigUInt(32)) + word(BigUInt(bytes.count)) + padded
    }

    /// An `aggregate3` result of successful calls returning `values`.
    private func aggregate(_ values: [Data?]) -> String {
        let items = values.map { value -> Data in
            let data = value ?? Data()
            let padded = data + Data(repeating: 0, count: (32 - data.count % 32) % 32)

            return word(BigUInt(value == nil ? 0 : 1)) + word(BigUInt(64)) + word(BigUInt(data.count)) + padded
        }

        var offset = items.count * 32
        var offsets = Data()

        for item in items {
            offsets += word(BigUInt(offset))
            offset += item.count
        }

        let body = word(BigUInt(32)) + word(BigUInt(items.count)) + offsets + items.reduce(Data(), +)

        return "0x" + body.map { String(format: "%02x", $0) }.joined()
    }

    @Test func erc20TokenInfosDecodesNameSymbolAndDecimalsPerToken() async throws {
        let stub = stubbedResult(aggregate([
            abiString("Tether"), abiString("USDT"), word(BigUInt(6)),
            abiString("Dai"), abiString("DAI"), word(BigUInt(18))
        ]))

        let infos = try await makeClient(stub).erc20TokenInfos(tokens: [someAddress, someOtherAddress])

        #expect(infos.count == 2)
        #expect(infos[0]?.name == "Tether")
        #expect(infos[0]?.symbol == "USDT")
        #expect(infos[0]?.decimals == 6)
        #expect(infos[1]?.symbol == "DAI")
        #expect(infos[1]?.decimals == 18)
    }

    @Test func erc20TokenInfosIsNilForATokenWithAFailedCall() async throws {
        let stub = stubbedResult(aggregate([
            abiString("Tether"), abiString("USDT"), word(BigUInt(6)),
            abiString("Broken"), nil, word(BigUInt(18))
        ]))

        let infos = try await makeClient(stub).erc20TokenInfos(tokens: [someAddress, someOtherAddress])

        #expect(infos[0] != nil)
        #expect(infos[1] == nil)
    }

    @Test func erc20TokenInfosOfNoTokensSendsNothing() async throws {
        let stub = stubbedResult("0x")

        #expect(try await makeClient(stub).erc20TokenInfos(tokens: []).isEmpty)
        #expect(stub.capturedBody == nil)
    }
}
