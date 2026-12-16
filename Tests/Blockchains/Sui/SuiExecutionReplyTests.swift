// A node that answers `ExecuteTransaction` with something else than the result of that transaction. It may have been
// executed all the same, so the outcome is unknown.

import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2Posix
import GRPCProtobuf
import Testing
import WalletKitGRPC
@testable import WalletKit

@Suite(.timeLimit(.minutes(1)))
struct SuiExecutionReplyTests {
    struct Reply: CustomTestStringConvertible, Sendable {
        let testDescription: String
        let digest: String?
        let effects: Data?
    }

    private static let transaction = Data("signed".utf8)
    private static let digest = SuiGRPCClient.identifier(of: transaction)
    private static let otherDigest = SuiGRPCClient.identifier(of: Data("other".utf8))

    @Test func theMatchingReplyIsReturned() async throws {
        try await withNode(answering: Reply(testDescription: "", digest: Self.digest, effects: Data([1, 2]))) { client in
            let result = try await client.executeTransactionWithEffects(
                transactionData: Self.transaction,
                signature: Data([1])
            )

            #expect(result.digest == Self.digest)
            #expect(result.effects == Data([1, 2]))
            #expect(try await client.broadcast(transactionData: Self.transaction, signature: Data([1])) == Self.digest)
        }
    }

    @Test(arguments: [
        Reply(testDescription: "another digest", digest: otherDigest, effects: Data([1])),
        Reply(testDescription: "digest in another case", digest: digest.lowercased(), effects: Data([1])),
        Reply(testDescription: "empty effects", digest: digest, effects: Data()),
        Reply(testDescription: "no digest", digest: nil, effects: Data([1])),
        Reply(testDescription: "no effects", digest: digest, effects: nil)
    ])
    func anIncompleteOrForeignReplyLeavesTheOutcomeUnknown(reply: Reply) async throws {
        try await withNode(answering: reply) { client in
            await expectUnknown {
                try await client.executeTransactionWithEffects(
                    transactionData: Self.transaction,
                    signature: Data([1])
                ).digest
            }
        }
    }

    @Test(arguments: [otherDigest, nil])
    func aBroadcastNeedsItsOwnDigest(digest: String?) async throws {
        try await withNode(answering: Reply(testDescription: "", digest: digest, effects: nil)) { client in
            await expectUnknown {
                try await client.broadcast(transactionData: Self.transaction, signature: Data([1]))
            }
        }
    }

    private func expectUnknown(_ send: () async throws -> String) async {
        do {
            let digest = try await send()
            Issue.record("expected an unknown outcome, got \(digest)")
        } catch let BroadcastError.outcomeUnknown(identifier, _) {
            #expect(identifier == Self.digest)
        } catch {
            Issue.record("expected an unknown outcome, got \(error)")
        }
    }

    private func withNode(
        answering reply: Reply,
        _ body: @Sendable (SuiGRPCClient) async throws -> Void
    ) async throws {
        let server = GRPCServer(
            transport: .http2NIOPosix(
                address: .ipv4(host: "127.0.0.1", port: 0),
                transportSecurity: .plaintext
            ),
            services: [ExecutionService(reply: reply)]
        )

        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await server.serve() }

            let address = try #require(try await server.listeningAddress?.ipv4)
            try await body(SuiGRPCClient(host: address.host, port: address.port, useTLS: false))

            server.beginGracefulShutdown()
            group.cancelAll()
        }
    }
}

private struct ExecutionService: RegistrableRPCService {
    let reply: SuiExecutionReplyTests.Reply

    func registerMethods<Transport: ServerTransport>(with router: inout RPCRouter<Transport>) {
        typealias Method = Sui_Rpc_V2_TransactionExecutionService.Method.ExecuteTransaction

        router.registerHandler(
            forMethod: Method.descriptor,
            deserializer: ProtobufDeserializer<Method.Input>(),
            serializer: ProtobufSerializer<Method.Output>()
        ) { _, _ in
            StreamingServerResponse(single: ServerResponse(message: .with {
                if let digest = reply.digest {
                    $0.transaction.digest = digest
                }

                if let effects = reply.effects {
                    $0.transaction.effects.bcs.value = effects
                }
            }))
        }
    }
}
