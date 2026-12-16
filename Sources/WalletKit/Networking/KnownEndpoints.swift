//
//  KnownEndpoints.swift
//  WalletKit
//
//  Copyright © 2026 Reefr Wallet. All rights reserved.
//

import Foundation
import RequestPool

/// The quotas of the servers WalletKit talks to.
///
/// A rate is set only where the provider's limit is confirmed. Everywhere else, custom nodes included, requests
/// go out freely until the server refuses one.
///
/// A scope keeps the first policy it is used with, so everything that names the same scope must set the same one.
/// That includes the app using WalletKit: it gets the scope of its own requests from ``restScope(of:)``.
public enum KnownEndpoints {
    /// Origins with a confirmed rate, kept below it.
    private static let confirmedRates: [String: Double] = [
        "https://api.trongrid.io": 5,
        "https://arbitrum-sepolia.blockscout.com": 2,
        "https://arbitrum.blockscout.com": 2,
        "https://blockstream.info": 1,
        "https://eth-sepolia.blockscout.com": 2,
        "https://eth.blockscout.com": 2,
        "https://nile.trongrid.io": 5
    ]

    /// Documented as 100 requests per minute and address: 10 at once and 1.45 per second stay under it.
    private static let hyperliquidRate = RatePolicy.known(perSecond: 1.45, burst: 10, largestCost: 10, oversize: .split)

    private static let hyperliquidHosts: Set<String> = ["rpc.hyperliquid-testnet.xyz", "rpc.hyperliquid.xyz"]

    /// Blockfrost for `projectId`: 10 requests per second and address with bursts of 500, over all networks, and
    /// a daily allowance per project.
    static func blockfrost(_ url: URL, projectId: String?) -> RequestEndpoint {
        guard isBlockfrost(url) else {
            return rest(url, key: projectId)
        }

        let ban = PeriodScope("blockfrost-address")
        let project = PeriodScope(ScopeId("blockfrost-project", secret: projectId ?? ""))

        return RequestEndpoint(
            id: EndpointId(RequestEndpoint.origin(of: url)),
            rateScope: RateScope("blockfrost-address", .known(perSecond: 8, burst: 100)),
            periodScopes: [project, ban]
        ) { reply in
            guard case let .http(reply) = reply else {
                return nil
            }

            return switch reply.status {
            case 402: .period(project.id, end: .at(nextUTCMidnight(after: Date())))
            // Banned for ignoring earlier refusals. For how long isn't documented.
            case 418: .period(ban.id)
            default: nil
            }
        }
    }

    /// The Electrum server at `host`.
    static func electrum(host: String, port: UInt16) -> RequestEndpoint {
        let origin = "electrum://\(host):\(port)"

        return RequestEndpoint(
            id: EndpointId(origin),
            rateScope: RateScope(ScopeId(origin), .adaptive())
        ) { reply in
            // ElectrumX answers this and closes the session. Fulcrum only drops the connection.
            guard
                case let .rpcError(error) = reply, error.code == -101,
                error.message.localizedCaseInsensitiveContains("excessive resource usage")
            else {
                return nil
            }

            return .rate(ScopeId(origin))
        }
    }

    /// Whether `url` is Blockfrost's own, which documents that it doesn't process requests over its limits.
    static func isBlockfrost(_ url: URL) -> Bool {
        url.host()?.hasSuffix(".blockfrost.io") ?? false
    }

    /// The JSON-RPC node at `url`.
    static func jsonRPC(_ url: URL) -> RequestEndpoint {
        let isHyperliquid = url.host().map(hyperliquidHosts.contains) ?? false
        let rate = isHyperliquid ? hyperliquidRate : confirmedRate(of: RequestEndpoint.origin(of: url))
        return RequestEndpoint(url: url, rate: rate ?? .adaptive(largestCost: 20, oversize: .split))
    }

    /// A REST API whose refusals are plain HTTP 429.
    ///
    /// - Parameter key: The API key its allowance belongs to.
    static func rest(_ url: URL, key: String? = nil) -> RequestEndpoint {
        endpoint(url, key: key)
    }

    /// The Sui full node at `host`.
    static func sui(host: String, port: Int) -> RequestEndpoint {
        let origin = "grpc://\(host):\(port)"
        return RequestEndpoint(id: EndpointId(origin), rateScope: RateScope(ScopeId(origin), .adaptive()))
    }

    /// toncenter, which may refuse with status 200 and the real one in the body.
    static func toncenter(_ url: URL, key: String?) -> RequestEndpoint {
        struct Refusal: Decodable {
            let code: Int?
            let ok: Bool
        }

        let scope = restScope(of: RequestEndpoint.origin(of: url)).id

        return endpoint(url, key: key) { reply in
            guard
                // Results can be large; refusals aren't.
                case let .http(reply) = reply, reply.status == 200, reply.data.count < 1_024,
                let refusal = try? JSONDecoder().decode(Refusal.self, from: reply.data),
                !refusal.ok, refusal.code == 429
            else {
                return nil
            }

            return .rate(scope)
        }
    }

    static func nextUTCMidnight(after date: Date) -> Date {
        let day = 86_400.0
        return Date(timeIntervalSince1970: (date.timeIntervalSince1970 / day).rounded(.down) * day + day)
    }

    private static func confirmedRate(of origin: String) -> RatePolicy? {
        confirmedRates[origin].map { .known(perSecond: $0, burst: 1, oversize: .split) }
    }

    /// The rate scope of plain HTTP requests to the server at `url`, whatever they are for.
    ///
    /// Where the rate isn't confirmed, not the scope of JSON-RPC calls to the same origin: they come in batches,
    /// which need a larger burst than single requests should get.
    public static func restScope(of url: URL) -> RateScope {
        restScope(of: RequestEndpoint.origin(of: url))
    }

    private static func restScope(of origin: String) -> RateScope {
        confirmedRate(of: origin).map { RateScope(ScopeId(origin), $0) }
            ?? RateScope(ScopeId(origin + " REST"), .adaptive())
    }

    private static func endpoint(
        _ url: URL,
        key: String?,
        classifier: RequestEndpoint.Classifier? = nil
    ) -> RequestEndpoint {
        let origin = RequestEndpoint.origin(of: url)

        return RequestEndpoint(
            id: EndpointId(origin),
            rateScope: restScope(of: origin),
            periodScopes: [PeriodScope(ScopeId(origin, secret: key ?? ""))],
            classifier: classifier
        )
    }
}

extension RequestChannel {
    /// The calling activity's channel, or a shared one outside any.
    static var ambient: RequestChannel {
        current ?? RequestPool.shared.channel("WalletKit")
    }
}
