// Electrum over a real socket, against a server that may never answer.

import Foundation
import Network
import RequestPool
import Synchronization
import Testing
@testable import WalletKit

/// Answers each request line with `reply`'s result, or not at all for `nil`.
private final class ElectrumServer: Sendable {
    let connections = CallLog()
    let requests = CallLog()
    private let listener: NWListener
    private let reply: @Sendable (_ method: String) -> String?

    init(reply: @escaping @Sendable (_ method: String) -> String?) throws {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        listener = try NWListener(using: parameters)
        self.reply = reply
    }

    /// Returns the port.
    func start() async throws -> UInt16 {
        listener.newConnectionHandler = { [self] connection in
            connections.record()
            connection.start(queue: .global())
            receive(from: connection, buffered: Data())
        }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready:
                    listener.stateUpdateHandler = nil
                    continuation.resume()
                case let .failed(error):
                    listener.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                default:
                    break
                }
            }

            listener.start(queue: .global())
        }

        return try #require(listener.port).rawValue
    }

    func stop() {
        listener.newConnectionHandler = nil
        listener.cancel()
    }

    private func receive(from connection: NWConnection, buffered: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [self] data, _, isComplete, error in
            var lines = (buffered + (data ?? Data())).split(separator: 0x0A, omittingEmptySubsequences: false)
            let rest = lines.popLast().map { Data($0) } ?? Data()

            for line in lines {
                answer(Data(line), on: connection)
            }

            guard error == nil, !isComplete else {
                connection.cancel()
                return
            }

            receive(from: connection, buffered: rest)
        }
    }

    private func answer(_ line: Data, on connection: NWConnection) {
        guard
            let request = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
            let method = request["method"] as? String,
            let id = request["id"] as? Int
        else {
            return
        }

        requests.record(method)

        if let result = reply(method) {
            connection.send(content: Data("{\"id\":\(id),\"result\":\"\(result)\"}\n".utf8), completion: .idempotent)
        }
    }
}

@Suite(.timeLimit(.minutes(1)))
struct ElectrumConnectionTests {
    private static let broadcast = "blockchain.transaction.broadcast"

    /// Runs `body` in its own pool, against a server that answers only `answered`.
    private func withConnection(
        useTLS: Bool = false,
        connectTimeout: Duration = .seconds(30),
        responseTimeout: Duration = .seconds(30),
        _ body: @Sendable @escaping (ElectrumConnection, ElectrumServer) async throws -> Void
    ) async throws {
        let server = try ElectrumServer { $0 == "answered" ? "yes" : nil }
        let port = try await server.start()
        defer { server.stop() }

        let connection = ElectrumConnection(
            host: "127.0.0.1",
            port: port,
            useTLS: useTLS,
            connectTimeout: connectTimeout,
            responseTimeout: responseTimeout
        )

        try await RequestPool(storage: .none).channel("test").run("test", priority: .standard) {
            try await body(connection, server)
        }

        await connection.disconnect()
    }

    private static func submit(through connection: ElectrumConnection) async throws -> String {
        try await Submission(identifier: "txid").run { log in
            try await ElectrumClient(connection: connection)
                .submit(rawTransactionHex: "00", identifier: "txid", log: log)
        }
    }

    private static func wait(until condition: () -> Bool) async throws {
        while !condition() {
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private static func expectAnAnswer(from connection: ElectrumConnection) async throws {
        #expect(try await connection.call(method: "answered", params: []) as? String == "yes")
    }

    /// The server allows six requests at once, so a seventh runs only once their slots are free.
    @Test func cancelledCallsGiveTheirSlotsBack() async throws {
        try await withConnection { connection, server in
            let calls = (0 ..< 6).map { _ in
                Task { _ = try await connection.call(method: "ignored", params: []) }
            }

            try await Self.wait { server.requests.calls.count == 6 }
            calls.forEach { $0.cancel() }

            for call in calls {
                await #expect(throws: CancellationError.self) { try await call.value }
            }

            try await Self.expectAnAnswer(from: connection)
            #expect(server.connections.calls.count == 1)
        }
    }

    @Test func anUnansweredCallFailsAndTheNextOneReconnects() async throws {
        try await withConnection(responseTimeout: .milliseconds(200)) { connection, server in
            await #expect(throws: BlockchainClientError.self) {
                _ = try await connection.call(method: "ignored", params: [])
            }

            try await Self.expectAnAnswer(from: connection)
            #expect(server.connections.calls.count == 2)
        }
    }

    @Test func anUnansweredCallLeavesAWorkingConnectionOpen() async throws {
        try await withConnection(responseTimeout: .milliseconds(500)) { connection, server in
            let ignored = Task { _ = try await connection.call(method: "ignored", params: []) }
            try await Self.wait { server.requests.calls == ["ignored"] }
            try await Self.expectAnAnswer(from: connection)

            await #expect(throws: BlockchainClientError.self) { try await ignored.value }
            try await Self.expectAnAnswer(from: connection)
            #expect(server.connections.calls.count == 1)
        }
    }

    @Test func aBroadcastWithoutAnAnswerIsUnknown() async throws {
        try await withConnection(responseTimeout: .milliseconds(200)) { connection, _ in
            let error = await broadcastFailure { try await Self.submit(through: connection) }
            #expect(error?.unknownIdentifier == "txid")
        }
    }

    @Test func aBroadcastCancelledAfterSendingIsUnknown() async throws {
        try await withConnection { connection, server in
            let task = Task { try await Self.submit(through: connection) }
            try await Self.wait { server.requests.calls == [Self.broadcast] }
            task.cancel()

            let error = await broadcastFailure { try await task.value }
            #expect(error?.unknownIdentifier == "txid")
            #expect(error?.underlying is CancellationError)
        }
    }

    /// The server accepts the connection but never answers the TLS handshake.
    @Test func aConnectionThatNeverOpensFailsWithoutSending() async throws {
        try await withConnection(useTLS: true, connectTimeout: .milliseconds(200)) { connection, _ in
            let error = await broadcastFailure { try await Self.submit(through: connection) }
            #expect(error?.isNotSent == true)
        }
    }

    @Test func aBroadcastCancelledWhileConnectingWasNotSent() async throws {
        try await withConnection(useTLS: true) { connection, server in
            let task = Task { try await Self.submit(through: connection) }
            try await Self.wait { !server.connections.calls.isEmpty }
            task.cancel()

            let error = await broadcastFailure { try await task.value }
            #expect(error?.isNotSent == true)
            #expect(error?.underlying is CancellationError)
        }
    }

    @Test func cancellingTheCallerThatConnectsLeavesTheConnectionToOthers() async throws {
        try await withConnection { connection, server in
            let first = Task {
                // Cancelled before it starts.
                while !Task.isCancelled {
                    await Task.yield()
                }

                try await connection.connect()
            }

            first.cancel()
            await #expect(throws: CancellationError.self) { try await first.value }

            try await Self.expectAnAnswer(from: connection)
            #expect(server.connections.calls.count == 1)
        }
    }
}
