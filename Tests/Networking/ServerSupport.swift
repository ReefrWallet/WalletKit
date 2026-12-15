import Foundation
import RequestPool
import RequestPoolTestServer
import Synchronization
@testable import WalletKit

/// A running server, and an unshared pool to reach it through.
struct Fixture {
    let channel: RequestChannel
    let server: TestServer
    let url: URL

    /// Runs `operation` with this fixture's pool in place of the shared one.
    func run<Value: Sendable>(_ operation: () async throws -> Value) async throws -> Value {
        try await channel.run("test", priority: .standard, operation: operation)
    }
}

/// Runs `body` against a server that answers with `handler`, then stops it.
func withServer<Value>(
    limits: [TestServer.Limit] = [],
    handler: @escaping TestServer.Handler,
    body: (Fixture) async throws -> Value
) async throws -> Value {
    let server = TestServer(limits: limits, handler: handler)
    let url = try await server.start()
    let channel = RequestPool(storage: .none, tagsRequests: true).channel("test")
    let result: Result<Value, any Error>

    do {
        result = .success(try await body(Fixture(channel: channel, server: server, url: url)))
    } catch {
        result = .failure(error)
    }

    await server.stop()
    return try result.get()
}

/// Counts and names calls.
final class CallLog: Sendable {
    private let names = Mutex<[String]>([])

    var calls: [String] {
        names.withLock { $0 }
    }

    /// Returns how many calls there have been, this one included.
    @discardableResult
    func record(_ name: String = "call") -> Int {
        names.withLock {
            $0.append(name)
            return $0.count
        }
    }
}

extension BroadcastError {
    var unknownIdentifier: String? {
        guard case let .outcomeUnknown(identifier, _) = self else {
            return nil
        }

        return identifier
    }

    var isNotSent: Bool {
        guard case .notSent = self else {
            return false
        }

        return true
    }

    var isRejected: Bool {
        guard case .rejected = self else {
            return false
        }

        return true
    }
}

/// What `operation` throws, or `nil`.
func broadcastFailure(_ operation: () async throws -> some Any) async -> BroadcastError? {
    do {
        _ = try await operation()
        return nil
    } catch {
        return error as? BroadcastError
    }
}
