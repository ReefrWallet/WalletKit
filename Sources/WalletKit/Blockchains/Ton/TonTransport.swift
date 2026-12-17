//
//  TonTransport.swift
//  WalletKit
//
//  Copyright © 2026 Reefr Wallet. All rights reserved.
//

import Foundation
import RequestPool

/// The HTTP layer under ``TonClient``; replaceable in tests.
protocol TonTransport: Sendable {
    func get(_ url: URL) async throws -> Data
    func post(_ url: URL, body: Data) async throws -> Data
    /// A POST that must not be replayed after an ambiguous failure: only a rate-limit refusal (429, the request
    /// was not processed) is retried; a 503 is left to the caller's reconciliation. For ``Submission``, so
    /// RequestPool's errors aren't translated.
    func submit(_ url: URL, body: Data, log: AttemptLog) async throws -> Data
}

/// toncenter, through the shared request pool.
struct TonCenterTransport: TonTransport {
    static let callTimeout: TimeInterval = 10

    let apiKey: String?
    let session: URLSession?

    func get(_ url: URL) async throws -> Data {
        try await read(url)
    }

    func post(_ url: URL, body: Data) async throws -> Data {
        try await read(url, body: body)
    }

    func submit(_ url: URL, body: Data, log: AttemptLog) async throws -> Data {
        try await send(url, body: body, replay: .throttledOnly, log: log)
    }

    private func read(_ url: URL, body: Data? = nil) async throws -> Data {
        do {
            return try await send(url, body: body, replay: .reads)
        } catch {
            throw TonClient.translated(error)
        }
    }

    private func send(_ url: URL, body: Data?, replay: ReplayPolicy, log: AttemptLog? = nil) async throws -> Data {
        var request = URLRequest(url: url, timeoutInterval: Self.callTimeout)
        request.httpBody = body
        request.httpMethod = body == nil ? "GET" : "POST"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "X-API-Key")

        return try await RequestChannel.ambient.send(
            request,
            to: KnownEndpoints.toncenter(url, key: apiKey),
            replay: replay,
            session: session,
            log: log
        ).data
    }
}

extension TonClient {
    /// Reports any refused HTTP request as an `rpcError` with its status.
    static func translated(_ error: any Error) -> any Error {
        guard case let TransportError.status(reply) = error else {
            return BlockchainClientError.translated(error)
        }

        return BlockchainClientError.rpcError(code: reply.status, message: reply.excerpt)
    }
}
