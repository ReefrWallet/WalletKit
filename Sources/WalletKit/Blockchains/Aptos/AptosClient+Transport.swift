//
//  AptosClient+Transport.swift
//  WalletKit
//
//  Copyright © 2026 Reefr Wallet. All rights reserved.
//

import Foundation
import RequestPool

// MARK: - Transport

enum AptosHTTPError: Swift.Error {
    case notFound
    case rejected(status: Int, errorCode: String?, message: String)
}

extension AptosClient {
    static let signedTransactionContentType = "application/x.aptos.signed_transaction+bcs"

    /// Node error codes for a duplicate of an already-accepted transaction.
    static let alreadySubmittedCodes: Set<String> = [
        "invalid_transaction_update", "sequence_number_too_old", "transaction_already_in_mempool"
    ]

    /// Whether the node refused a transaction because it already has it.
    static func isDuplicate(_ reply: HTTPReply) -> Bool {
        (try? JSONDecoder().decode(NodeErrorResponse.self, from: reply.data))?.errorCode
            .map(alreadySubmittedCodes.contains) ?? false
    }

    func url(_ path: String) -> URL {
        path.isEmpty ? endpoint : endpoint.appending(path: path)
    }

    func get<Response: Decodable>(_ path: String) async throws -> Response {
        let data = try await requestData(request(url(path)))

        do {
            return try JSONDecoder().decode(Response.self, from: data)
        } catch {
            throw BlockchainClientError.decodingFailed(reason: "Aptos \(path): \(error)")
        }
    }

    /// A GET without `body`, otherwise a POST.
    func request(_ url: URL, contentType: String? = nil, body: Data? = nil) -> URLRequest {
        var request = URLRequest(url: url, timeoutInterval: Self.callTimeout)
        request.httpBody = body
        request.httpMethod = body == nil ? "GET" : "POST"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey.map { "Bearer \($0)" }, forHTTPHeaderField: "Authorization")
        return request
    }

    /// Sends a request that must not change anything.
    func requestData(_ request: URLRequest) async throws -> Data {
        do {
            return try await send(request, replay: .reads)
        } catch {
            throw Self.translated(error)
        }
    }

    /// Leaves RequestPool's errors as they are.
    func send(_ request: URLRequest, replay: ReplayPolicy, log: AttemptLog? = nil) async throws -> Data {
        try await RequestChannel.ambient.send(
            request,
            to: KnownEndpoints.rest(request.url ?? endpoint, key: apiKey),
            replay: replay,
            session: session,
            log: log
        ).data
    }

    static func translated(_ error: any Swift.Error) -> any Swift.Error {
        guard case let TransportError.status(reply) = error else {
            return BlockchainClientError.translated(error)
        }

        if reply.status == 404 {
            return AptosHTTPError.notFound
        }

        let body = try? JSONDecoder().decode(NodeErrorResponse.self, from: reply.data)
        return AptosHTTPError.rejected(
            status: reply.status,
            errorCode: body?.errorCode,
            message: body?.message ?? reply.excerpt
        )
    }
}

extension AptosHTTPError: LocalizedError {
    var errorDescription: String? {
        switch self {
        case .notFound: "Not found on the Aptos node."
        case let .rejected(status, _, message): "Aptos node rejected the request (HTTP \(status)): \(message)"
        }
    }
}

private struct NodeErrorResponse: Decodable {
    let errorCode: String?
    let message: String?

    enum CodingKeys: String, CodingKey {
        case errorCode = "error_code"
        case message
    }
}

// MARK: - Decoding

/// An indexer `numeric`/`bigint`: a JSON number or a decimal string.
/// Kept as text so values beyond `UInt64` survive.
struct AptosIndexerNumber: Decodable, Sendable, CustomStringConvertible {
    let description: String

    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()

        if let string = try? container.decode(String.self) {
            description = string
        } else if let integer = try? container.decode(Int64.self) {
            description = String(integer)
        } else if let unsigned = try? container.decode(UInt64.self) {
            description = String(unsigned)
        } else {
            let decimal = try container.decode(Decimal.self)
            description = NSDecimalNumber(decimal: decimal).stringValue
        }
    }
}

extension KeyedDecodingContainer {
    /// A `u64` sent as a decimal string (Aptos, Blockfrost) or a JSON number.
    func decodeNumericString(forKey key: Key) throws -> UInt64 {
        guard let value = try decodeNumericStringIfPresent(forKey: key) else {
            throw DecodingError.keyNotFound(key, .init(codingPath: codingPath, debugDescription: "missing \(key)"))
        }

        return value
    }

    func decodeNumericStringIfPresent(forKey key: Key) throws -> UInt64? {
        if let string = try? decodeIfPresent(String.self, forKey: key) {
            guard let value = UInt64(string) else {
                throw DecodingError.dataCorruptedError(forKey: key, in: self, debugDescription: "not a u64: \(string)")
            }

            return value
        }

        return try decodeIfPresent(UInt64.self, forKey: key)
    }

    func decodeNumericUInt32(forKey key: Key) throws -> UInt32 {
        let value = try decodeNumericString(forKey: key)
        guard let narrowed = UInt32(exactly: value) else {
            throw DecodingError.dataCorruptedError(forKey: key, in: self, debugDescription: "not a u32: \(value)")
        }

        return narrowed
    }
}
