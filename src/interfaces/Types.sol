// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

/// @notice The role a key holds for one owner.
/// @dev The passkey is a public key, not an address, so `roleOf` never returns `Passkey`.
/// It is listed so signatures and events can name every role.
enum KeyRole {
    None,
    Agent,
    Passkey,
    RuleKey,
    Watcher
}

/// @notice What an agent key is allowed to do at all.
enum Capability {
    Pay,
    Swap
}

/// @notice Where a payment stands.
/// @dev `Settled` is never written by a transaction. A held payment counts as settled once its hold has ended
/// without a cancel.
enum PaymentStatus {
    None,
    Held,
    Settled,
    Cancelled
}

/// @notice The kind of request the policy is asked about.
enum ActionKind {
    Pay,
    Swap,
    Unwrap
}

/// @notice The policy's answer to an action.
enum Decision {
    Reject,
    Settle,
    Hold
}

/// @notice One request handed to the policy.
/// @param kind What is being attempted.
/// @param key The key that sent the transaction.
/// @param owner The owner the key acts for.
/// @param recipient Who would be paid. Zero for a swap or an unwrap.
/// @param asset The underlying asset of the protected token involved.
/// @param amount The amount, in the asset's own units.
/// @param assetOut The asset a swap would end in. Zero unless `kind` is `Swap`.
/// @param passkeyApproved True when the token has already verified a passkey approval for exactly this action.
struct Action {
    ActionKind kind;
    address key;
    address owner;
    address recipient;
    address asset;
    uint256 amount;
    address assetOut;
    bool passkeyApproved;
}

/// @notice The rules a payment was sent under. They do not change after it is sent.
/// @param holdLength Seconds the payment stays cancellable.
/// @param policy The policy code that decided it.
struct PaymentTerms {
    uint64 holdLength;
    address policy;
}

/// @notice A payment that has arrived but can still be cancelled by the sender's side.
/// @param sender The owner whose settled balance paid.
/// @param receiver The account credited with a held balance.
/// @param amount The amount held, in the token's units.
/// @param sentAt When it was sent.
/// @param endsAt When the hold ends. From then on it counts as settled and cannot be cancelled.
/// @param terms The terms fixed when it was sent.
/// @param swappedOnce True once the receiver has used the one allowed swap of a held balance.
/// @param cancelled True once it has been cancelled.
struct HeldPayment {
    address sender;
    address receiver;
    uint256 amount;
    uint64 sentAt;
    uint64 endsAt;
    PaymentTerms terms;
    bool swappedOnce;
    bool cancelled;
}

/// @notice An agent key's spending right. The only way a key other than the owner's can spend.
/// @param perWindow The most the key may spend in one window, counted in USDC.
/// @param window The window length in seconds.
/// @param perPaymentCap An optional cap on a single payment, counted in USDC. Zero means none.
/// @param expiry After this time the key can spend nothing.
/// @param canPay True if the key may pay.
/// @param canSwap True if the key may swap.
/// @param discretionary The opt-in amount payable at once to sellers outside the trusted list. Zero unless the
/// owner opted in.
/// @param refillOnReview True if the discretionary amount refills only when the owner clears the review queue.
struct Budget {
    uint256 perWindow;
    uint64 window;
    uint256 perPaymentCap;
    uint64 expiry;
    bool canPay;
    bool canSwap;
    uint256 discretionary;
    bool refillOnReview;
}

/// @notice What a key has used of its budget.
/// @param windowStart When the current window began.
/// @param spent Spent in the current window, counted in USDC. A cancel does not reduce it.
/// @param discretionarySpent Spent from the discretionary amount since the last review.
struct BudgetUsage {
    uint64 windowStart;
    uint256 spent;
    uint256 discretionarySpent;
}

/// @notice An unwrap waiting out its delay.
/// @param amount The amount set aside.
/// @param readyAt When it can be finished.
struct PendingUnwrap {
    uint256 amount;
    uint64 readyAt;
}

/// @notice A passkey's public key.
/// @dev In this build an ordinary secp256k1 key stands in for the passkey, so these are its coordinates. A real
/// passkey is a P-256 key with the same shape.
struct PasskeyPublicKey {
    uint256 x;
    uint256 y;
}

/// @notice The message an owner's passkey signs to let one payment through.
/// @param owner The owner approving.
/// @param token The protected token the approval is for.
/// @param recipient The exact recipient.
/// @param amount The exact amount.
/// @param nonce Used once.
/// @param deadline After this time the approval is void.
struct PasskeyApproval {
    address owner;
    address token;
    address recipient;
    uint256 amount;
    uint256 nonce;
    uint64 deadline;
}

/// @notice The message an owner's passkey signs to start an unwrap.
struct UnwrapApproval {
    address owner;
    address token;
    uint256 amount;
    uint256 nonce;
    uint64 deadline;
}

/// @notice A rule change or key replacement that weakens protection and is waiting out its delay.
/// @param owner The owner it applies to.
/// @param changeHash Hash of the encoded change.
/// @param proposedAt When it was proposed.
/// @param readyAt When it can be executed.
/// @param vetoed True once vetoed. A vetoed change can never be executed.
/// @param executed True once executed.
struct PendingChange {
    address owner;
    bytes32 changeHash;
    uint64 proposedAt;
    uint64 readyAt;
    bool vetoed;
    bool executed;
}

/// @notice A policy upgrade waiting out the timelock.
struct QueuedUpgrade {
    address newPolicy;
    uint64 queuedAt;
    uint64 readyAt;
    bool executed;
}
