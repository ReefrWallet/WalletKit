//
//  BlockchainTransactionBuilderOptions.swift
//  WalletKit
//
//  Created by Andrey Yurkevich on 29/08/2026.
//  Copyright © 2026 Reefr Wallet. All rights reserved.
//

import BigInt
import Foundation

/// An option passed to
/// ``BlockchainTransactionBuilderProtocol/buildTransfer(sender:recipient:amount:token:options:)``.
/// Use an empty array for default behavior. Builders ignore unsupported
/// options.
public enum BlockchainTransactionBuilderOptions: Sendable {
    /// Override the gas parameters for an Aptos transaction.
    ///
    /// `nil` sub-fields fall back to simulated or fetched values.
    case aptosGasOverride(maxGasAmount: UInt64?, gasUnitPrice: UInt64?)

    /// Build a legacy EIP-155 transaction instead of the default EIP-1559
    /// (type-2) transaction.
    case legacyEip155

    /// ABI-encoded call data for a native ETH transfer: the recipient is called with the amount as its value.
    /// ERC-20 transfers reject it.
    case ethereumCallData(Data)

    /// Override the EIP-1559 fee fields for an Ethereum transaction.
    ///
    /// `nil` sub-fields fall back to the value fetched from the node.
    case ethereumFeeOverride(maxFeePerGas: BigUInt?, maxPriorityFeePerGas: BigUInt?, gasLimit: BigUInt?)

    /// Override the gas parameters for a Sui transaction.
    ///
    /// `nil` sub-fields fall back to simulated or fetched values.
    case suiGasOverride(budget: UInt64?, price: UInt64?)

    /// Override the fee rate for a Bitcoin transaction.
    ///
    /// `nil` falls back to the rate fetched from the configured backend.
    case bitcoinFeeOverride(feeRateSatPerVByte: UInt64?)

    /// Sets the lovelace carried by a Cardano native-asset recipient output.
    /// ADA transfers ignore this value; token outputs must satisfy the ledger's
    /// minimum-ADA requirement.
    case cardanoRecipientLovelace(UInt64?)

    /// Caps the SUN a TRC-20 smart-contract call may consume for Energy and
    /// Bandwidth. This is a spending limit, not a validator priority fee.
    case tronFeeLimit(UInt64?)

    /// ABI-encoded call data for a TRX transfer: the recipient contract is called with the amount as its call value.
    /// TRC-20 transfers reject it.
    case tronCallData(Data)

    /// The note (`raw_data.data`) of a Tron transaction. The network charges a memo fee for it.
    case tronMemo(Data)

    /// Forces the bounce flag of a TON transfer. Without it the recipient's friendly-address
    /// tag decides; a raw address is resolved from the recipient's on-chain state.
    case tonBounce(Bool)

    /// A text comment attached to a TON transfer.
    case tonComment(String)

    /// The Gram, in nanograms, attached to a TON Jetton transfer to pay its downstream execution. Unused Gram returns to
    /// the sender. Without it the builder attaches ``TonTransactionBuilder/defaultJettonAttachment``.
    case tonJettonAttachment(BigUInt)

    /// The Gram, in nanograms, a TON wallet must hold to send, as quoted for the actual message. For a Jetton transfer
    /// that is the attachment plus fees (default: ``TonTransactionBuilder/jettonFeeReserve`` beyond the attachment);
    /// for Gram it is the fees beyond the amount (default: ``TonTransactionBuilder/gramFeeReserve``).
    case tonRequiredGram(BigUInt)

    /// Overrides the compute-unit price (the priority fee, in
    /// µLamports per compute unit validators are paid on top of the
    /// base fee) and/or compute-unit limit for a Solana transaction.
    ///
    /// `microLamportsPerComputeUnit` defaults to the cluster's recent
    /// median priority fee when `nil`. `computeUnitLimit` is left
    /// unset (the runtime's default per-instruction budget applies) when
    /// `nil`. Only meaningful for Solana — other chains ignore this.
    case solanaPriorityFee(microLamportsPerComputeUnit: UInt64?, computeUnitLimit: UInt32?)
}
