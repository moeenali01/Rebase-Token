# ⚡ Rebase Token

> A yield-bearing ERC-20 token where every holder earns continuous linear interest, locked in at the moment they first receive tokens.

---

## Table of Contents

- [Overview](#overview)
- [Architecture](#architecture)
- [Key Concepts](#key-concepts)
- [Core Features](#core-features)
- [Contract Reference](#contract-reference)
- [Access Control](#access-control)
- [Interest Rate Mechanics](#interest-rate-mechanics)
- [Test Suite](#test-suite)
- [Getting Started](#getting-started)

---

## Overview

The **Rebase Token (RBT)** is an ERC-20 token that automatically accrues interest for every holder over time. Instead of a rebasing supply that adjusts for all holders simultaneously, each user's interest rate is **individually snapshotted** at the time they first receive tokens — whether through deposits, transfers, or future bridge arrivals.

The protocol is built around a simple **Vault** that accepts ETH, mints RBT 1:1 to depositors, and redeems RBT back for ETH (principal + all accrued interest) at any time.

```
┌─────────────────────────────────────────────────────────────────┐
│                        PROTOCOL OVERVIEW                        │
├──────────────────────────┬──────────────────────────────────────┤
│         User             │            Protocol                  │
│                          │                                      │
│  deposit ETH ──────────► │  Vault ──mint(rate)──► RebaseToken  │
│                          │                                      │
│  redeem RBT  ──────────► │  Vault ◄──burn()────── RebaseToken  │
│                          │         └── pays ETH + interest      │
└──────────────────────────┴──────────────────────────────────────┘
```

---

## Architecture

```
src/
├── RebaseToken.sol       — ERC-20 with per-user linear interest
├── Vault.sol             — ETH deposit & redemption gateway
└── Interfaces/
    └── IRebaseToken.sol  — Interface consumed by Vault

test/
└── Rebasetoken.t.sol     — Comprehensive Foundry test suite (9 categories)
```

---

## Key Concepts

### 1. Per-User Interest Rate Snapshot

When a user deposits or receives tokens for the first time, the **global interest rate at that exact moment** is permanently locked to their address. Subsequent global rate changes do not affect them.

```
Global Rate Timeline
──────────────────────────────────────────────────────────► time

  5e10                4e10               2e10
  ─────────────┬───────────────────┬──────────────────────
               │                   │
             Alice               Bob
             deposits            deposits
             rate = 5e10         rate = 2e10

  Alice always earns at 5e10
  Bob  always earns at 2e10
```

### 2. Linear Interest Model

Interest accrues linearly (not compounding) since the last time a user's balance was settled:

```
balance = principal × (1 + rate × Δt / PRECISION_FACTOR)

Where:
  rate             = user's personal interest rate (per second)
  Δt               = seconds since last balance update
  PRECISION_FACTOR = 1e18
```

### 3. Principal vs. Virtual Balance

| Function | What it returns |
|---|---|
| `principalBalanceOf(user)` | Last **stored** on-chain balance (no pending interest) |
| `balanceOf(user)` | Stored balance **+** all accrued but unminted interest |

Pending interest is only committed to storage when `mint`, `burn`, `transfer`, or `transferFrom` is triggered — a lazy-evaluation pattern that avoids costly global state updates.

```
                       deposit                  transfer/burn/mint
                          │                           │
principal balance: ───────●───────────────────────────●──────► increases
virtual balance:   ───────●────────────────────────────╱──────► grows continuously
                          └── both equal at start
```

### 4. Rate Can Only Decrease

The global interest rate can only be **lowered** by the owner — never raised. This is a protocol safety guarantee so new depositors can never be promised a higher rate than currently exists.

```
Valid:    5e10  →  4e10  →  3e10  →  0    ✓
Invalid:  5e10  →  6e10                   ✗  (reverts)
Invalid:  5e10  →  5e10                   ✗  (equal also reverts)
```

### 5. Transfer Rate Inheritance

```
Receiving tokens for the FIRST time:
  recipient.rate = sender.rate          (inherits sender's rate)

Receiving tokens when ALREADY holding:
  recipient.rate = unchanged            (existing rate protected)
```

This prevents a malicious user with a low rate from force-downgrading a higher-rate holder by sending them a tiny amount.

---

## Core Features

### Deposit

```solidity
vault.deposit{value: 1 ether}();
```

- Accepts ETH and mints an equal amount of RBT to the sender.
- Caller's interest rate is set to the **current global rate**.
- Any previously accrued interest is settled first via `_mintAccruedInterest`.

### Redeem

```solidity
vault.redeem(amount);            // redeem a specific amount
vault.redeem(type(uint256).max); // redeem entire balance
```

- Burns RBT and sends equivalent ETH back to the caller.
- Because `balanceOf` includes all accrued interest, the user receives their principal **plus all earned yield**.

### Transfer / TransferFrom

```solidity
rebaseToken.transfer(recipient, amount);
rebaseToken.transferFrom(sender, recipient, amount);
```

- Accrued interest for both sender and recipient is settled before tokens move.
- Rate inheritance rules apply (see Key Concepts section above).
- `type(uint256).max` as amount resolves to the caller's full `balanceOf`.

### Interest Rate Management

```solidity
rebaseToken.setInterestRate(newRate); // owner only, must be strictly lower
```

### Role Management

```solidity
rebaseToken.grantMintAndBurnRole(vaultAddress); // owner only
```

---

## Contract Reference

### RebaseToken.sol

| Function | Access | Description |
|---|---|---|
| `mint(to, value, rate)` | `MINT_AND_BURN_ROLE` | Mints tokens, settles accrued interest first |
| `burn(from, value)` | `MINT_AND_BURN_ROLE` | Burns tokens, settles accrued interest first |
| `balanceOf(user)` | `public view` | Returns principal + accrued interest |
| `principalBalanceOf(user)` | `external view` | Returns stored principal only |
| `transfer(recipient, amount)` | `public` | ERC-20 transfer with interest settlement |
| `transferFrom(sender, recipient, amount)` | `public` | ERC-20 transferFrom with interest settlement |
| `setInterestRate(newRate)` | `onlyOwner` | Decreases global rate |
| `getInterestRate()` | `external view` | Returns current global rate |
| `getUserInterestRate(user)` | `external view` | Returns user's locked-in rate |
| `grantMintAndBurnRole(address)` | `onlyOwner` | Grants mint/burn privileges |

### Vault.sol

| Function | Access | Description |
|---|---|---|
| `deposit()` | `external payable` | Accepts ETH, mints RBT 1:1 |
| `redeem(amount)` | `external` | Burns RBT, returns ETH + yield |
| `receive()` | `external payable` | Allows vault to accept reward ETH top-ups |

### IRebaseToken.sol

Minimal interface used by `Vault` to interact with `RebaseToken` in a cleanly decoupled way — enables future upgradability.

---

## Access Control

The contract inherits from both OpenZeppelin `Ownable` and `AccessControl`:

```
┌──────────────────────────────────────────────────┐
│                  Access Control                   │
├──────────────────────┬───────────────────────────┤
│        Role          │       Permissions          │
├──────────────────────┼───────────────────────────┤
│  Owner (Ownable)     │  setInterestRate()         │
│                      │  grantMintAndBurnRole()    │
├──────────────────────┼───────────────────────────┤
│  MINT_AND_BURN_ROLE  │  mint()                    │
│  (AccessControl)     │  burn()                    │
│                      │  (assigned to: Vault)      │
└──────────────────────┴───────────────────────────┘
```

---

## Interest Rate Mechanics

The default initial rate is `5e10` (per second, precision-scaled at `1e18`).

### Example: 1 ETH deposited for 1 hour at rate `5e10`

```
interest = 1e18 × 5e10 × 3600 / 1e18
         = 1.8e14 wei
         ≈ 0.00018 ETH

balance after 1hr ≈ 1.00018 ETH
```

### Annual Yield Estimates (1 ETH principal)

| Rate | Approx. Annual Yield |
|---|---|
| `5e10` | ~0.158 ETH |
| `3e10` | ~0.095 ETH |
| `2e10` | ~0.063 ETH |
| `1e10` | ~0.032 ETH |
| `0`    | 0 ETH      |

---

## Test Suite

### Run all tests

```shell
forge test -vv
```

### Run with custom fuzz iterations

```shell
forge test --fuzz-runs 5000 -vv
```

> Default fuzz runs are set to `1280` in `foundry.toml`. Fuzz depth is `128`.

---

The test file `test/Rebasetoken.t.sol` is structured into **9 categories**:

### Category 1 — Setup & Deployment

Verifies correct initial state after deployment.

| Test | What it checks |
|---|---|
| `testInitialInterestRate` | Global rate starts at `5e10` |
| `testTokenMetadata` | Name = `"RebaseToken"`, symbol = `"RBT"` |

---

### Category 2 — Access Control

Ensures unauthorized callers are rejected from privileged functions.

| Test | What it checks |
|---|---|
| `testSetInterestRateRevertsForNonOwner` | Non-owner cannot change rate |
| `testGrantMintAndBurnRoleRevertsForNonOwner` | Non-owner cannot grant roles |
| `testMintRevertsWithoutRole` | Direct mint rejected without `MINT_AND_BURN_ROLE` |
| `testBurnRevertsWithoutRole` | Direct burn rejected without `MINT_AND_BURN_ROLE` |

---

### Category 3 — Interest Rate Mechanics

Validates enforcement and snapshot behavior of the rate system.

| Test | What it checks |
|---|---|
| `testOwnerCanDecreaseInterestRate` | Owner can lower rate successfully |
| `testSetInterestRateRevertsOnIncrease` | Rate increase reverts with `RebaseToken__InterestRateCanOnlyDecrease` |
| `testSetInterestRateRevertsOnEqual` | Same-rate set also reverts |
| `testSetInterestRateEmitsEvent` | `InterestRateSet` event is emitted with correct value |
| `testRateChangeDoesNotAffectExistingDepositors` | Global rate change does not retroactively alter locked rates |

---

### Category 4 — Deposit & Minting

Covers basic and edge-case deposit scenarios, including fuzz testing.

| Test | What it checks |
|---|---|
| `testDeposit` *(fuzz)* | Tokens minted 1:1; balance grows linearly with time |
| `testDepositZero` | Zero ETH deposit yields zero balance, no revert |
| `testMultipleDepositsSameUser` | Second deposit settles accrued interest before adding new principal |
| `testDepositEmitsEvent` | `Deposit(user, amount)` event emitted correctly |
| `testUsersGetDifferentRatesAfterRateDecrease` | Later depositor gets the lower current rate |

---

### Category 5 — Redeem & Burning

Validates full and partial redemptions, the max-uint shortcut, and failure modes.

| Test | What it checks |
|---|---|
| `testRedeemStraightAway` *(fuzz)* | Immediate redeem returns exact deposited amount |
| `testRedeemAfterTime` *(fuzz)* | Redeem after time returns principal + yield as ETH |
| `testPartialRedeem` | Partial redeem leaves remaining balance still accruing interest |
| `testRedeemMaxUint` | `type(uint256).max` correctly resolves and redeems full balance |
| `testRedeemRevertsWhenVaultHasInsufficientETH` | Reverts with `Vault__RedeemFailed` when vault is short on ETH |
| `testRedeemEmitsEvent` | `Redeem(user, amount)` event emitted correctly |
| `testCannotRedeemMoreThanBalance` | Over-redeem reverts (ERC-20 burn underflow) |

---

### Category 6 — Transfer Mechanics

Tests rate inheritance rules and correctness across all transfer scenarios.

| Test | What it checks |
|---|---|
| `testTransfer` *(fuzz)* | Recipient inherits sender's rate on first receipt |
| `testTransferDoesNotOverrideExistingRecipientRate` | Existing holder's rate cannot be downgraded by a transfer |
| `testTransferMaxUint` | `type(uint256).max` transfer resolves to full `balanceOf` |
| `testBothPartiesAccrueInterestAfterTransfer` | Both sender and recipient continue earning post-transfer |
| `testTransferFrom` | Approved spender can move tokens correctly |
| `testTransferFromMaxUint` | `type(uint256).max` in `transferFrom` sends full balance |
| `testTransferFromRevertsWithoutAllowance` | No allowance → revert |
| `testTransferToSelf` | Self-transfer does not change balance or rate |

---

### Category 7 — Multi-User & Complex Flow Scenarios

End-to-end flows involving multiple actors, rate changes, and transfers.

| Test | What it checks |
|---|---|
| `testComplexMultiUserFlow` | Full lifecycle: deposit → accrue → rate change → transfer → redeem |
| `testInterestIsolationBetweenUsers` | One user's actions do not affect another user's yield |

---

### Category 8 — Vault Edge Cases

Vault-specific behaviors including ETH reception and failure paths.

| Test | What it checks |
|---|---|
| `testVaultReceivesETH` | Vault accepts direct ETH via `receive()` |
| `testRedeemFailsWhenRecipientRejectsETH` | ETH-rejecting contract triggers `Vault__RedeemFailed` |

---

### Category 9 — Precision & Boundary Tests

Stress tests for extreme values, edge cases, and very long time horizons.

| Test | What it checks |
|---|---|
| `testPrincipalVsBalanceOf` | `principalBalanceOf` stays flat while `balanceOf` grows |
| `testPrincipalUpdatesAfterInterestMint` | Principal catches up to `balanceOf` after interest is minted |
| `testSmallDepositAccruesInterest` | 1 million wei still earns measurable interest over 30 days |
| `testLongTermInterestNoOverflow` | No arithmetic overflow after 10 years of accrual |
| `testBalanceOfZeroForEmptyAddress` | Returns 0 — no divide-by-zero panic |
| `testInterestRateZeroForNewAddress` | Uninitialised user rate is 0 |
| `testMultipleSequentialRateDecreases` | Rate decreaseable step-by-step down to 0 |
| `testZeroRateNoInterestAccrual` | New depositors at rate 0 earn nothing over time |

---

## Getting Started

### Prerequisites

- [Foundry](https://book.getfoundry.sh/getting-started/installation)

### Install dependencies

```shell
forge install
```

### Build

```shell
forge build
```

### Test

```shell
forge test
```

### Format

```shell
forge fmt
```

### Gas snapshot

```shell
forge snapshot
```

---

*Built with [Foundry](https://getfoundry.sh/) · OpenZeppelin Contracts v5 · Solidity ^0.8.24*
