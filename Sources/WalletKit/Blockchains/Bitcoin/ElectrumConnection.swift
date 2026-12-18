//
//  ElectrumConnection.swift
//  WalletKit
//

import Foundation
import Network
import RequestPool

/// Actor-isolated transport for the Electrum wire protocol:
/// newline-delimited JSON-RPC 2.0 over TCP or TLS, via `Network.framework`
/// (no Combine, per this repo's async/await convention). Correlates
/// responses to requests by `id`; routes `id`-less notifications
/// (subscription pushes) to every subscriber registered with
/// ``addSubscriber(method:onNotification:onFailure:)``.
///
/// Long-lived and shared (see `BitcoinBackendSession`): when the
/// connection fails or the server closes it, every in-flight request and
/// subscriber is failed and the next call opens a fresh connection.
///
/// Deliberately minimal for now: one request in flight per `id` (no
/// batching), and no `server.ping` keepalive loop or `server.version`
/// handshake yet — a follow-up once this is exercised against a real
/// server.
actor ElectrumConnection {
    private enum ConnectionState {
        case idle
        case connecting([Int: CheckedContinuation<Void, Error>])
        case ready
    }

    private struct PendingResponse {
        let continuation: CheckedContinuation<Any, Error>
        let deadline: Task<Void, Error>
    }

    private struct Subscriber {
        let onNotification: @Sendable (Any) -> Void
        let onFailure: @Sendable (any Error) -> Void
    }

    private let host: NWEndpoint.Host
    private let port: NWEndpoint.Port
    private let useTLS: Bool
    private let endpoint: RequestEndpoint
    private let connectTimeout: Duration
    private let responseTimeout: Duration
    private let sendOverride: (@Sendable (String, [Any]) async throws -> Any)?
    private var connection: NWConnection?
    /// Tells the current connection's callbacks from late ones of a replaced connection,
    /// which may have had the same address and thus `ObjectIdentifier`.
    private var connectionId: Int?
    private var state: ConnectionState = .idle
    private var connectDeadline: Task<Void, Error>?
    private var lastReceived: ContinuousClock.Instant?
    private var receiveBuffer = Data()
    private var nextId = 0
    private var pendingResponses: [Int: PendingResponse] = [:]
    private var subscribers: [String: [UUID: Subscriber]] = [:]

    /// - Parameters:
    ///   - host: The Electrum server's hostname.
    ///   - port: The Electrum server's port.
    ///   - useTLS: Whether to connect over TLS (`ssl://`) rather than
    ///     plain TCP (`tcp://`).
    ///   - connectTimeout: How long connecting may take, TLS included.
    ///   - responseTimeout: How long the server may take to answer a
    ///     request. Until then the request occupies a slot of the pool.
    init(
        host: String,
        port: UInt16,
        useTLS: Bool,
        connectTimeout: Duration = .seconds(15),
        responseTimeout: Duration = .seconds(30),
        sendOverride: (@Sendable (String, [Any]) async throws -> Any)? = nil
    ) {
        guard let endpointPort = NWEndpoint.Port(rawValue: port) else {
            preconditionFailure("invalid Electrum port \(port)")
        }

        self.host = NWEndpoint.Host(host)
        self.port = endpointPort
        self.useTLS = useTLS
        endpoint = KnownEndpoints.electrum(host: host, port: port)
        self.connectTimeout = connectTimeout
        self.responseTimeout = responseTimeout
        self.sendOverride = sendOverride
    }

    deinit {
        connection?.cancel()
    }

    /// Establishes the connection if it isn't already, waiting until it's
    /// ready to send/receive. Safe to call repeatedly — a second call
    /// while connecting joins the same wait; a call once ready returns
    /// immediately; a call after the connection dropped opens a new one.
    ///
    /// Cancelling a call leaves the connection attempt to the others.
    func connect() async throws {
        if case .ready = state {
            return
        }

        if case .idle = state {
            open()
        }

        let id = makeId()

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                guard case var .connecting(waiters) = state else {
                    continuation.resume(throwing: BlockchainClientError.transportError(reason: "connection reset"))
                    return
                }

                waiters[id] = continuation
                state = .connecting(waiters)
            }
        } onCancel: {
            Task { await self.cancelConnectWaiter(id) }
        }
    }

    /// Sends a single JSON-RPC request, which must not change anything, and
    /// awaits its `result`, as the raw decoded JSON value
    /// (`String`/`NSNumber`/`[Any]`/`[String: Any]`/`NSNull`) — callers
    /// extract the shape they expect.
    ///
    /// - Throws: ``BlockchainClientError`` on a transport failure, or if
    ///   the server returns a JSON-RPC `error` object.
    func call(method: String, params: [Any]) async throws -> Any {
        try await translatingErrors {
            try await perform(method: method, params: params, replay: .reads, log: nil)
        }
    }

    /// Broadcasts a transaction. For ``Submission``, so errors aren't translated.
    /// Returns the server's `result`.
    func submit(rawTransactionHex: String, log: AttemptLog) async throws -> Any {
        try await perform(
            method: "blockchain.transaction.broadcast",
            params: [rawTransactionHex],
            replay: .never,
            log: log
        )
    }

    private func perform(method: String, params: [Any], replay: ReplayPolicy, log: AttemptLog?) async throws -> Any {
        let params = JSONBox(value: params)
        let scope = endpoint.rateScope.id

        return try await RequestChannel.ambient.perform(
            on: endpoint,
            replay: replay,
            log: log,
            classify: { error in
                switch error {
                case BlockchainClientError.quotaExceeded: .quota(.rate(scope))
                case BlockchainClientError.rpcError: .failed
                case is ConnectionFailure: .unreachable
                default: .lost
                }
            },
            operation: { [self] in
                if let sendOverride {
                    return JSONBox(value: try await sendOverride(method, params.value))
                }

                return JSONBox(value: try await send(method: method, params: params.value))
            }
        ).value
    }

    private func send(method: String, params: [Any]) async throws -> Any {
        do {
            try await connect()
            try Task.checkCancellation()
        } catch {
            throw ConnectionFailure(isCancellation: error is CancellationError, reason: error.localizedDescription)
        }

        guard let connection else {
            throw ConnectionFailure(reason: "connection reset")
        }

        let id = makeId()
        let payload: [String: Any] = ["id": id, "method": method, "params": params]
        var framed: Data
        do {
            framed = try JSONSerialization.data(withJSONObject: payload)
        } catch {
            throw BlockchainClientError.decodingFailed(reason: "could not encode request: \(error)")
        }

        framed.append(0x0A)

        // Cancelled or timed out, the server may still have the request. Its late reply is ignored.
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pendingResponses[id] = PendingResponse(continuation: continuation, deadline: responseDeadline(for: id))

                connection.send(content: framed, completion: .contentProcessed { [weak self] error in
                    guard let error else {
                        return
                    }

                    let failure = BlockchainClientError.transportError(reason: error.localizedDescription)
                    Task { await self?.settle(id, .failure(failure)) }
                })
            }
        } onCancel: {
            Task { await self.settle(id, .failure(CancellationError())) }
        }
    }

    /// Registers handlers for `id`-less notifications for `method` (a
    /// subscription push, e.g. `blockchain.headers.subscribe`'s follow-up
    /// updates). Every subscriber for a method receives every push.
    ///
    /// When the connection drops, `onFailure` is called once and the
    /// subscriber is removed — the server forgets subscriptions with the
    /// connection, so the caller must subscribe again.
    ///
    /// - Returns: A token for ``removeSubscriber(method:id:)``.
    func addSubscriber(
        method: String,
        onNotification: @escaping @Sendable (Any) -> Void,
        onFailure: @escaping @Sendable (any Error) -> Void
    ) -> UUID {
        let id = UUID()
        subscribers[method, default: [:]][id] = Subscriber(onNotification: onNotification, onFailure: onFailure)
        return id
    }

    /// Removes a subscriber added by
    /// ``addSubscriber(method:onNotification:onFailure:)``.
    func removeSubscriber(method: String, id: UUID) {
        subscribers[method]?[id] = nil
    }

    /// Tears down the connection, failing every request and subscriber
    /// still active. The next call reconnects.
    func disconnect() {
        reset(BlockchainClientError.transportError(reason: "disconnected"))
    }

    // MARK: - Private

    private func makeId() -> Int {
        defer { nextId += 1 }
        return nextId
    }

    /// Starts connecting, for callers about to wait in `state`.
    private func open() {
        let connection = NWConnection(host: host, port: port, using: useTLS ? .tls : .tcp)
        let connectionId = makeId()
        self.connection = connection
        self.connectionId = connectionId
        receiveBuffer.removeAll()
        state = .connecting([:])

        connectDeadline = Task { [weak self, connectTimeout] in
            try await Task.sleep(for: connectTimeout)
            await self?.connectTimedOut(connectionId)
        }

        connection.stateUpdateHandler = { [weak self] newState in
            Task { await self?.handleStateChange(newState, of: connectionId) }
        }

        connection.start(queue: .global(qos: .userInitiated))
    }

    private func cancelConnectWaiter(_ id: Int) {
        guard case var .connecting(waiters) = state, let waiter = waiters.removeValue(forKey: id) else {
            return
        }

        state = .connecting(waiters)
        waiter.resume(throwing: CancellationError())
    }

    private func connectTimedOut(_ connectionId: Int) {
        guard isCurrent(connectionId), case .connecting = state else {
            return
        }

        reset(BlockchainClientError.transportError(reason: "timed out connecting"))
    }

    private func responseDeadline(for id: Int) -> Task<Void, Error> {
        let sentAt = ContinuousClock.now

        return Task { [weak self, responseTimeout] in
            try await Task.sleep(for: responseTimeout)
            await self?.responseTimedOut(id, sentAt: sentAt)
        }
    }

    /// A connection that brought nothing since the request is taken for dead, so that the next call reconnects.
    private func responseTimedOut(_ id: Int, sentAt: ContinuousClock.Instant) {
        guard pendingResponses[id] != nil else {
            return
        }

        let error = BlockchainClientError.transportError(reason: "the server didn't answer in time")

        if let lastReceived, lastReceived >= sentAt {
            settle(id, .failure(error))
        } else {
            reset(error)
        }
    }

    private func isCurrent(_ connectionId: Int) -> Bool {
        connectionId == self.connectionId
    }

    private func handleStateChange(_ newState: NWConnection.State, of connectionId: Int) {
        // Late callbacks from a connection already replaced by `reset(_:)`.
        guard isCurrent(connectionId) else {
            return
        }

        switch newState {
        case .ready:
            guard case let .connecting(waiters) = state else {
                return
            }

            connectDeadline?.cancel()
            state = .ready
            receiveNext()
            for waiter in waiters.values { waiter.resume() }

        case let .failed(nwError):
            reset(BlockchainClientError.transportError(reason: nwError.localizedDescription))

        case let .waiting(nwError):
            // The server is unreachable; Network.framework would retry
            // indefinitely, leaving callers hanging. Fail now — the next
            // call tries again.
            if case .connecting = state {
                reset(BlockchainClientError.transportError(reason: nwError.localizedDescription))
            }

        case .cancelled:
            reset(BlockchainClientError.transportError(reason: "connection cancelled"))

        default:
            break
        }
    }

    /// Drops the current connection so the next call opens a new one,
    /// failing connect waiters, in-flight requests and subscribers.
    private func reset(_ error: Error) {
        let previous = connection
        connection = nil
        connectionId = nil
        connectDeadline?.cancel()

        if case let .connecting(waiters) = state {
            for waiter in waiters.values { waiter.resume(throwing: error) }
        }

        state = .idle
        receiveBuffer.removeAll()
        for id in Array(pendingResponses.keys) { settle(id, .failure(error)) }

        let dropped = subscribers.values.flatMap(\.values)
        subscribers.removeAll()
        for subscriber in dropped { subscriber.onFailure(error) }

        previous?.cancel()
    }

    /// Ends request `id`, unless it already has.
    private func settle(_ id: Int, _ result: Result<Any, Error>) {
        guard let response = pendingResponses.removeValue(forKey: id) else {
            return
        }

        response.deadline.cancel()
        response.continuation.resume(with: result)
    }

    private func receiveNext() {
        guard let connection, let connectionId else {
            return
        }

        connection.receive(
            minimumIncompleteLength: 1,
            maximumLength: 64 * 1024
        ) { [weak self] data, _, isComplete, error in
            Task { await self?.handleReceive(data: data, isComplete: isComplete, error: error, of: connectionId) }
        }
    }

    private func handleReceive(data: Data?, isComplete: Bool, error: Error?, of connectionId: Int) {
        guard isCurrent(connectionId) else {
            return
        }

        if let data, !data.isEmpty {
            lastReceived = .now
            receiveBuffer.append(data)
            processBufferedLines()
        }

        if let error {
            reset(BlockchainClientError.transportError(reason: error.localizedDescription))
            return
        }

        guard !isComplete else {
            reset(BlockchainClientError.transportError(reason: "connection closed by peer"))
            return
        }

        receiveNext()
    }

    private func processBufferedLines() {
        while let newlineIndex = receiveBuffer.firstIndex(of: 0x0A) {
            let lineData = receiveBuffer[..<newlineIndex]
            receiveBuffer.removeSubrange(...newlineIndex)
            guard !lineData.isEmpty else {
                continue
            }

            handleLine(Data(lineData))
        }
    }

    private func handleLine(_ line: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else {
            return
        }

        if let id = object["id"] as? Int {
            if let errorObject = object["error"] as? [String: Any] {
                let code = errorObject["code"] as? Int ?? 0
                let message = errorObject["message"] as? String ?? "\(errorObject)"
                let signal = endpoint.signal(for: .rpcError(JSONRPCError(code: code, message: message)))
                let error: BlockchainClientError = signal == nil
                    ? .rpcError(code: code, message: message)
                    : .quotaExceeded(code: code, message: message, retryAfter: nil)

                settle(id, .failure(error))
                return
            }

            guard let result = object["result"] else {
                settle(id, .failure(BlockchainClientError.invalidResponse(reason: "response missing result")))
                return
            }

            settle(id, .success(result))
        } else if let method = object["method"] as? String, let methodSubscribers = subscribers[method] {
            let params = object["params"] ?? [Any]()
            for subscriber in methodSubscribers.values { subscriber.onNotification(params) }
        }
    }
}

/// Decoded JSON, which is never mutated.
private struct JSONBox<Value>: @unchecked Sendable {
    let value: Value
}
