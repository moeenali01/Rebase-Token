// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {console, Test} from "forge-std/Test.sol";
import {Vault} from "../src/Vault.sol";
import {IRebaseToken} from "../src/Interfaces/IRebaseToken.sol";
import {RebaseToken} from "../src/RebaseToken.sol";

/*//////////////////////////////////////////////////////////////
//                      TEST STRATEGY                         //
//////////////////////////////////////////////////////////////
//
// This test suite verifies the RebaseToken and Vault contracts
// with the following categories:
//
// 1. SETUP & DEPLOYMENT
//    - Correct initial state (interest rate, token metadata)
//
// 2. ACCESS CONTROL
//    - Only owner can set interest rate / grant roles
//    - Only MINT_AND_BURN_ROLE can mint/burn
//    - Unauthorized callers are rejected
//
// 3. INTEREST RATE MECHANICS
//    - Rate can only decrease (never increase or stay equal)
//    - Users lock in the global rate at deposit time
//    - Rate changes don't affect existing depositors
//
// 4. DEPOSIT & MINTING
//    - Basic deposit mints correct token amount
//    - Interest accrues linearly over time
//    - Multiple deposits by same user accumulate correctly
//    - Zero-value deposit edge case
//
// 5. REDEEM & BURNING
//    - Immediate redeem returns exact deposit
//    - Redeem after time includes accrued interest
//    - Partial redeem leaves remaining balance intact
//    - type(uint256).max redeem redeems entire balance
//    - Redeem fails when vault has insufficient ETH
//    - Cannot redeem more than balance
//
// 6. TRANSFER MECHANICS
//    - Recipient inherits sender's rate on first transfer
//    - Recipient keeps their OWN rate if already holding tokens
//    - Both parties accrue interest correctly after transfer
//    - transferFrom works with approvals
//    - type(uint256).max transfer sends entire balance
//
// 7. MULTI-USER SCENARIOS
//    - Users depositing at different rates earn different yields
//    - Interest isolation between users
//    - Complex deposit → rate change → deposit → transfer flows
//
// 8. VAULT EDGE CASES
//    - Vault receives ETH via receive()
//    - Redeem reverts if ETH send fails (rejecting contract)
//    - Deposit event emission
//    - Redeem event emission
//
// 9. PRECISION & BOUNDARY
//    - principalBalanceOf vs balanceOf divergence over time
//    - Very small deposits and interest accrual
//    - Very long time periods
//////////////////////////////////////////////////////////////*/

contract RebaseTokenTest is Test {
    Vault public vault;
    RebaseToken public rebaseToken;
    address public user = makeAddr("user");
    address public owner = makeAddr("owner");

    uint256 public constant SEND_VALUE = 1e18;

    // ──────────────────────────────────────────────
    //  SETUP
    // ──────────────────────────────────────────────

    function setUp() public {
        vm.startPrank(owner);
        // Deploy contracts
        rebaseToken = new RebaseToken();
        vault = new Vault(IRebaseToken(address(rebaseToken)));

        // Grant the vault the mint and burn role so it can call mint/burn on the token
        rebaseToken.grantMintAndBurnRole(address(vault));

        // Fund the vault with ETH so it can pay out redemptions
        vm.deal(address(vault), SEND_VALUE);
        vm.stopPrank();
    }

    /// @dev Helper to fund the vault with additional ETH for interest payouts
    function addRewardsToVault(uint256 amount) public {
        vm.deal(address(this), amount);
        (bool success,) = payable(address(vault)).call{value: amount}("");
        require(success, "ETH transfer failed");
    }

    // ================================================================
    //                  1. SETUP & DEPLOYMENT TESTS
    // ================================================================

    /// @notice Verify that deployment sets the correct initial global interest rate
    function testInitialInterestRate() public view {
        uint256 rate = rebaseToken.getInterestRate();
        assertEq(rate, 5e10, "Initial global interest rate should be 5e10");
    }

    /// @notice Verify token name and symbol are set correctly
    function testTokenMetadata() public view {
        assertEq(rebaseToken.name(), "RebaseToken");
        assertEq(rebaseToken.symbol(), "RBT");
    }

    // ================================================================
    //                  2. ACCESS CONTROL TESTS
    // ================================================================

    /// @notice Non-owner cannot call setInterestRate
    /// @dev Strategy: Prank as a random user and expect a revert from Ownable
    function testSetInterestRateRevertsForNonOwner() public {
        vm.prank(user);
        vm.expectRevert();
        rebaseToken.setInterestRate(1e10);
    }

    /// @notice Non-owner cannot grant mint/burn roles
    function testGrantMintAndBurnRoleRevertsForNonOwner() public {
        vm.prank(user);
        vm.expectRevert();
        rebaseToken.grantMintAndBurnRole(user);
    }

    /// @notice Unauthorized address cannot call mint directly
    /// @dev Strategy: Without MINT_AND_BURN_ROLE, mint should revert via AccessControl
    function testMintRevertsWithoutRole() public {
        vm.prank(user);
        vm.expectRevert();
        rebaseToken.mint(user, 1000, 5e10);
    }

    /// @notice Unauthorized address cannot call burn directly
    function testBurnRevertsWithoutRole() public {
        vm.prank(user);
        vm.expectRevert();
        rebaseToken.burn(user, 1000);
    }

    // ================================================================
    //                  3. INTEREST RATE MECHANICS
    // ================================================================

    /// @notice Owner can decrease the interest rate
    function testOwnerCanDecreaseInterestRate() public {
        vm.prank(owner);
        rebaseToken.setInterestRate(4e10);
        assertEq(rebaseToken.getInterestRate(), 4e10, "Rate should be updated to 4e10");
    }

    /// @notice setInterestRate reverts when trying to increase the rate
    /// @dev Strategy: The contract enforces rates can only decrease to protect existing depositors
    function testSetInterestRateRevertsOnIncrease() public {
        vm.prank(owner);
        vm.expectRevert(
            abi.encodeWithSelector(RebaseToken.RebaseToken__InterestRateCanOnlyDecrease.selector, 5e10, 6e10)
        );
        rebaseToken.setInterestRate(6e10);
    }

    /// @notice setInterestRate reverts when setting the same rate (>= check)
    function testSetInterestRateRevertsOnEqual() public {
        vm.prank(owner);
        vm.expectRevert(
            abi.encodeWithSelector(RebaseToken.RebaseToken__InterestRateCanOnlyDecrease.selector, 5e10, 5e10)
        );
        rebaseToken.setInterestRate(5e10);
    }

    /// @notice InterestRateSet event is emitted when rate changes
    function testSetInterestRateEmitsEvent() public {
        vm.prank(owner);
        vm.expectEmit(false, false, false, true);
        emit RebaseToken.InterestRateSet(3e10);
        rebaseToken.setInterestRate(3e10);
    }

    /// @notice Interest rate changes do NOT retroactively affect existing depositors
    /// @dev Strategy: User deposits at rate A, owner lowers to rate B, user still earns at rate A
    function testRateChangeDoesNotAffectExistingDepositors() public {
        // User deposits at the initial rate (5e10)
        vm.startPrank(user);
        vm.deal(user, 1e18);
        vault.deposit{value: 1e18}();
        vm.stopPrank();

        uint256 userRateBefore = rebaseToken.getUserInterestRate(user);
        assertEq(userRateBefore, 5e10, "User should have the initial rate");

        // Owner decreases the global rate
        vm.prank(owner);
        rebaseToken.setInterestRate(2e10);

        // User's personal rate is unchanged
        uint256 userRateAfter = rebaseToken.getUserInterestRate(user);
        assertEq(userRateAfter, 5e10, "Existing user's rate must not change after global rate decrease");

        // Verify user still earns interest at the OLD rate
        vm.warp(block.timestamp + 1 hours);
        uint256 balance = rebaseToken.balanceOf(user);
        // Expected: 1e18 * (1 + 5e10 * 3600) / 1e18 = 1e18 + 180000000000000 = 1.00018e18
        assertGt(balance, 1e18, "User should earn interest at the locked-in rate");
    }

    // ================================================================
    //                  4. DEPOSIT & MINTING TESTS
    // ================================================================

    /// @notice Basic deposit mints tokens 1:1 and interest accrues over time (fuzz)
    function testDeposit(uint96 _amount) public {
        _amount = uint96(bound(_amount, 1e5, type(uint96).max));

        vm.startPrank(user);
        vm.deal(user, _amount);

        vault.deposit{value: _amount}();
        uint256 userBalance = rebaseToken.balanceOf(user);
        assertEq(userBalance, _amount, "User should receive rebase tokens equal to the deposited amount");

        // After 1 hour, balance should increase due to linear interest
        vm.warp(block.timestamp + 1 hours);
        uint256 userBalanceAfterOneHour = rebaseToken.balanceOf(user);
        assertGt(userBalanceAfterOneHour, userBalance, "Balance should increase after 1 hour");

        // After another hour, interest increment should be approximately equal (linear model)
        vm.warp(block.timestamp + 1 hours);
        uint256 userBalanceAfterTwoHours = rebaseToken.balanceOf(user);
        assertGt(userBalanceAfterTwoHours, userBalanceAfterOneHour, "Balance should increase after 2 hours");

        // After a full day, balance should continue growing
        vm.warp(block.timestamp + 1 days);
        uint256 userBalanceAfterOneDay = rebaseToken.balanceOf(user);
        assertGt(userBalanceAfterOneDay, userBalanceAfterTwoHours, "Balance should increase after 1 day");

        // Linear interest means equal increments per equal time period (within rounding)
        assertApproxEqAbs(
            userBalanceAfterTwoHours - userBalanceAfterOneHour, userBalanceAfterOneHour - userBalance, 1
        );

        vm.stopPrank();
    }

    /// @notice Depositing zero ETH should mint zero tokens with no revert
    function testDepositZero() public {
        vm.startPrank(user);
        vault.deposit{value: 0}();
        assertEq(rebaseToken.balanceOf(user), 0, "Zero deposit should yield zero balance");
        vm.stopPrank();
    }

    /// @notice Multiple deposits by the same user accumulate correctly
    /// @dev Strategy: First deposit starts accruing, second deposit should mint accrued
    ///      interest before adding new principal. The user's rate stays the same if
    ///      the global rate hasn't changed.
    function testMultipleDepositsSameUser() public {
        vm.startPrank(user);
        vm.deal(user, 2e18);

        // First deposit
        vault.deposit{value: 1e18}();
        assertEq(rebaseToken.balanceOf(user), 1e18);

        // Wait 1 hour for interest to accrue
        vm.warp(block.timestamp + 1 hours);
        uint256 balanceBeforeSecondDeposit = rebaseToken.balanceOf(user);
        assertGt(balanceBeforeSecondDeposit, 1e18, "Should have accrued interest");

        // Second deposit — this triggers _mintAccruedInterest inside mint()
        vault.deposit{value: 1e18}();
        uint256 balanceAfterSecondDeposit = rebaseToken.balanceOf(user);

        // Balance should be: accrued balance + new deposit
        assertApproxEqAbs(
            balanceAfterSecondDeposit,
            balanceBeforeSecondDeposit + 1e18,
            1, // rounding tolerance
            "Balance after second deposit should equal accrued + new deposit"
        );

        vm.stopPrank();
    }

    /// @notice Deposit event is emitted with correct parameters
    function testDepositEmitsEvent() public {
        vm.startPrank(user);
        vm.deal(user, 1e18);

        vm.expectEmit(true, false, false, true);
        emit Vault.Deposit(user, 1e18);
        vault.deposit{value: 1e18}();

        vm.stopPrank();
    }

    /// @notice User locks in global rate at deposit time; later depositor gets lower rate
    /// @dev Strategy: Deposit user1 at rate A, decrease rate, deposit user2 at rate B,
    ///      verify both have different rates and earn accordingly
    function testUsersGetDifferentRatesAfterRateDecrease() public {
        address user2 = makeAddr("user2");

        // User 1 deposits at the initial rate
        vm.startPrank(user);
        vm.deal(user, 1e18);
        vault.deposit{value: 1e18}();
        vm.stopPrank();

        // Owner decreases the global rate
        vm.prank(owner);
        rebaseToken.setInterestRate(2e10);

        // User 2 deposits at the new lower rate
        vm.startPrank(user2);
        vm.deal(user2, 1e18);
        vault.deposit{value: 1e18}();
        vm.stopPrank();

        // Verify they have different interest rates
        assertEq(rebaseToken.getUserInterestRate(user), 5e10, "User1 should have the original rate");
        assertEq(rebaseToken.getUserInterestRate(user2), 2e10, "User2 should have the lower rate");

        // After 1 day, user1 should have earned MORE interest than user2
        vm.warp(block.timestamp + 1 days);
        uint256 balance1 = rebaseToken.balanceOf(user);
        uint256 balance2 = rebaseToken.balanceOf(user2);

        assertGt(balance1, balance2, "Higher-rate user should have a larger balance after same time");
        assertGt(balance1, 1e18, "User1 should have earned interest");
        assertGt(balance2, 1e18, "User2 should have earned interest (at lower rate)");
    }

    // ================================================================
    //                  5. REDEEM & BURNING TESTS
    // ================================================================

    /// @notice Immediate redeem returns the exact deposited amount (fuzz)
    function testRedeemStraightAway(uint256 amount) public {
        amount = bound(amount, 1e5, type(uint96).max);

        vm.startPrank(user);
        vm.deal(user, amount);
        vault.deposit{value: amount}();

        vault.redeem(amount);

        uint256 balance = rebaseToken.balanceOf(user);
        assertEq(balance, 0, "Token balance should be zero after full redeem");
        vm.stopPrank();
    }

    /// @notice Redeem after time includes accrued interest (fuzz on amount & time)
    function testRedeemAfterTime(uint256 amount, uint256 time) public {
        amount = bound(amount, 1e5, type(uint96).max);
        time = bound(time, 1 hours, 365 days);

        vm.startPrank(user);
        vm.deal(user, amount);
        vault.deposit{value: amount}();
        vm.stopPrank();

        // Fast forward to accrue interest
        vm.warp(block.timestamp + time);
        uint256 balance = rebaseToken.balanceOf(user);
        addRewardsToVault(balance - amount); // ensure vault has enough ETH

        vm.startPrank(user);
        vault.redeem(balance);
        uint256 userEthBalance = user.balance;
        uint256 balanceAfterRedeem = rebaseToken.balanceOf(user);

        assertEq(balanceAfterRedeem, 0, "Token balance should be zero after full redeem");
        assertEq(balance, userEthBalance, "ETH received should equal the redeemed token balance");
        assertGt(userEthBalance, amount, "User should receive more ETH than deposited due to interest");
        vm.stopPrank();
    }

    /// @notice Partial redeem leaves remaining balance intact and still accruing
    /// @dev Strategy: Deposit, wait, redeem half, verify remaining half still earns interest
    function testPartialRedeem() public {
        uint256 depositAmount = 2e18;
        vm.startPrank(user);
        vm.deal(user, depositAmount);
        vault.deposit{value: depositAmount}();
        vm.stopPrank();

        // Accrue some interest
        vm.warp(block.timestamp + 1 days);
        uint256 fullBalance = rebaseToken.balanceOf(user);
        uint256 halfBalance = fullBalance / 2;

        // Ensure vault has enough ETH
        addRewardsToVault(fullBalance);

        vm.startPrank(user);
        vault.redeem(halfBalance);
        uint256 remainingBalance = rebaseToken.balanceOf(user);
        vm.stopPrank();

        // Remaining balance should be approximately half (within 1 wei rounding)
        assertApproxEqAbs(remainingBalance, fullBalance - halfBalance, 1, "Remaining should be ~half");

        // Remaining balance should continue to accrue interest
        vm.warp(block.timestamp + 1 days);
        uint256 balanceAfterMoreTime = rebaseToken.balanceOf(user);
        assertGt(balanceAfterMoreTime, remainingBalance, "Remaining tokens should still accrue interest");
    }

    /// @notice Redeem with type(uint256).max redeems the entire balance
    function testRedeemMaxUint() public {
        vm.startPrank(user);
        vm.deal(user, 1e18);
        vault.deposit{value: 1e18}();
        vm.stopPrank();

        vm.warp(block.timestamp + 1 days);
        uint256 balanceBefore = rebaseToken.balanceOf(user);
        addRewardsToVault(balanceBefore);

        vm.startPrank(user);
        vault.redeem(type(uint256).max);
        vm.stopPrank();

        assertEq(rebaseToken.balanceOf(user), 0, "Full balance should be redeemed with max uint");
        assertGt(user.balance, 0, "User should have received ETH");
    }

    /// @notice Redeem reverts when vault has insufficient ETH to pay out
    /// @dev Strategy: Use a vault with zero ETH balance to trigger the Vault__RedeemFailed error
    function testRedeemRevertsWhenVaultHasInsufficientETH() public {
        // Deploy a fresh vault with no ETH
        vm.startPrank(owner);
        Vault emptyVault = new Vault(IRebaseToken(address(rebaseToken)));
        rebaseToken.grantMintAndBurnRole(address(emptyVault));
        vm.stopPrank();

        vm.startPrank(user);
        vm.deal(user, 1e18);
        emptyVault.deposit{value: 1e18}();

        // Drain the vault's ETH (the deposit put 1e18 in, let's warp so user owes more than vault has)
        vm.warp(block.timestamp + 365 days);
        uint256 fullBalance = rebaseToken.balanceOf(user);

        // fullBalance > 1e18 (vault balance) so this should revert
        vm.expectRevert(Vault.Vault__RedeemFailed.selector);
        emptyVault.redeem(fullBalance);
        vm.stopPrank();
    }

    /// @notice Redeem emits the Redeem event with correct parameters
    function testRedeemEmitsEvent() public {
        vm.startPrank(user);
        vm.deal(user, 1e18);
        vault.deposit{value: 1e18}();

        vm.expectEmit(true, false, false, true);
        emit Vault.Redeem(user, 1e18);
        vault.redeem(1e18);

        vm.stopPrank();
    }

    /// @notice Cannot redeem more tokens than owned (ERC20 _burn should revert)
    function testCannotRedeemMoreThanBalance() public {
        vm.startPrank(user);
        vm.deal(user, 1e18);
        vault.deposit{value: 1e18}();

        // Try to redeem more than balance — _burn will underflow / revert
        vm.expectRevert();
        vault.redeem(2e18);
        vm.stopPrank();
    }

    // ================================================================
    //                  6. TRANSFER MECHANICS
    // ================================================================

    /// @notice Basic transfer: recipient inherits sender's interest rate (fuzz)
    function testTransfer(uint256 depositAmount, uint256 amountToSend) public {
        depositAmount = bound(depositAmount, 1e5, type(uint96).max);
        amountToSend = bound(amountToSend, 1e5, depositAmount);

        vm.startPrank(user);
        vm.deal(user, depositAmount);
        vault.deposit{value: depositAmount}();

        address recipient = makeAddr("recipient");
        rebaseToken.transfer(recipient, amountToSend);

        uint256 userInterestRate = rebaseToken.getUserInterestRate(user);
        uint256 receiverInterestRate = rebaseToken.getUserInterestRate(recipient);

        uint256 recipientBalance = rebaseToken.balanceOf(recipient);
        assertEq(recipientBalance, amountToSend, "Recipient should receive the transferred amount");
        assertEq(userInterestRate, receiverInterestRate, "Recipient should inherit sender's interest rate");
        vm.stopPrank();
    }

    /// @notice Recipient who already holds tokens should NOT have their rate overwritten
    /// @dev Strategy: This is critical — without this check, a malicious user with a low rate
    ///      could forcefully downgrade another user's higher rate by sending them 1 wei.
    function testTransferDoesNotOverrideExistingRecipientRate() public {
        address user2 = makeAddr("user2");

        // User deposits at rate 5e10
        vm.startPrank(user);
        vm.deal(user, 1e18);
        vault.deposit{value: 1e18}();
        vm.stopPrank();

        // Owner lowers rate
        vm.prank(owner);
        rebaseToken.setInterestRate(2e10);

        // User2 deposits at the new lower rate 2e10
        vm.startPrank(user2);
        vm.deal(user2, 1e18);
        vault.deposit{value: 1e18}();
        vm.stopPrank();

        assertEq(rebaseToken.getUserInterestRate(user), 5e10);
        assertEq(rebaseToken.getUserInterestRate(user2), 2e10);

        // User2 (lower rate) transfers tokens to User (higher rate)
        // User's rate must NOT be downgraded
        vm.prank(user2);
        rebaseToken.transfer(user, 0.5e18);

        assertEq(
            rebaseToken.getUserInterestRate(user),
            5e10,
            "Existing holder's rate must not be overwritten by a transfer from a lower-rate sender"
        );
    }

    /// @notice Transfer with type(uint256).max sends entire balance
    function testTransferMaxUint() public {
        address recipient = makeAddr("recipient");

        vm.startPrank(user);
        vm.deal(user, 1e18);
        vault.deposit{value: 1e18}();

        vm.warp(block.timestamp + 1 hours);
        uint256 fullBalance = rebaseToken.balanceOf(user);

        rebaseToken.transfer(recipient, type(uint256).max);

        assertEq(rebaseToken.balanceOf(user), 0, "Sender should have zero after max transfer");
        assertEq(rebaseToken.balanceOf(recipient), fullBalance, "Recipient should receive full balance");
        vm.stopPrank();
    }

    /// @notice Both sender and recipient accrue interest after a transfer
    /// @dev Strategy: After transfer, warp time, confirm both balances grow independently
    function testBothPartiesAccrueInterestAfterTransfer() public {
        address recipient = makeAddr("recipient");

        vm.startPrank(user);
        vm.deal(user, 2e18);
        vault.deposit{value: 2e18}();

        // Transfer half to recipient
        rebaseToken.transfer(recipient, 1e18);
        vm.stopPrank();

        uint256 userBalanceAtTransfer = rebaseToken.balanceOf(user);
        uint256 recipientBalanceAtTransfer = rebaseToken.balanceOf(recipient);

        // Warp 1 day and check both balances grew
        vm.warp(block.timestamp + 1 days);

        uint256 userBalanceAfter = rebaseToken.balanceOf(user);
        uint256 recipientBalanceAfter = rebaseToken.balanceOf(recipient);

        assertGt(userBalanceAfter, userBalanceAtTransfer, "Sender should accrue interest post-transfer");
        assertGt(
            recipientBalanceAfter, recipientBalanceAtTransfer, "Recipient should accrue interest post-transfer"
        );
    }

    /// @notice transferFrom works correctly with proper approval
    /// @dev Strategy: User approves a spender, spender calls transferFrom, tokens move correctly
    function testTransferFrom() public {
        address spender = makeAddr("spender");
        address recipient = makeAddr("recipient");

        vm.startPrank(user);
        vm.deal(user, 1e18);
        vault.deposit{value: 1e18}();

        // Approve spender
        rebaseToken.approve(spender, 0.5e18);
        vm.stopPrank();

        // Spender calls transferFrom
        vm.prank(spender);
        rebaseToken.transferFrom(user, recipient, 0.5e18);

        assertEq(rebaseToken.balanceOf(recipient), 0.5e18, "Recipient should receive tokens via transferFrom");
        assertEq(rebaseToken.getUserInterestRate(recipient), 5e10, "Recipient inherits sender's rate");
    }

    /// @notice transferFrom with type(uint256).max amount transfers full balance
    function testTransferFromMaxUint() public {
        address spender = makeAddr("spender");
        address recipient = makeAddr("recipient");

        vm.startPrank(user);
        vm.deal(user, 1e18);
        vault.deposit{value: 1e18}();

        vm.warp(block.timestamp + 1 hours);
        uint256 fullBalance = rebaseToken.balanceOf(user);

        // Approve max
        rebaseToken.approve(spender, type(uint256).max);
        vm.stopPrank();

        vm.prank(spender);
        rebaseToken.transferFrom(user, recipient, type(uint256).max);

        assertEq(rebaseToken.balanceOf(user), 0, "Sender should have zero after max transferFrom");
        assertEq(rebaseToken.balanceOf(recipient), fullBalance, "Recipient should receive full balance");
    }

    /// @notice transferFrom without sufficient allowance should revert
    function testTransferFromRevertsWithoutAllowance() public {
        address spender = makeAddr("spender");
        address recipient = makeAddr("recipient");

        vm.startPrank(user);
        vm.deal(user, 1e18);
        vault.deposit{value: 1e18}();
        vm.stopPrank();

        vm.prank(spender);
        vm.expectRevert();
        rebaseToken.transferFrom(user, recipient, 0.5e18);
    }

    /// @notice Transfer to self should not change balance or rate
    function testTransferToSelf() public {
        vm.startPrank(user);
        vm.deal(user, 1e18);
        vault.deposit{value: 1e18}();

        vm.warp(block.timestamp + 1 hours);
        uint256 balanceBefore = rebaseToken.balanceOf(user);
        uint256 rateBefore = rebaseToken.getUserInterestRate(user);

        rebaseToken.transfer(user, 0.5e18);

        // Balance should be the same (accrued interest is minted, then transfer is a no-op net)
        uint256 balanceAfter = rebaseToken.balanceOf(user);
        assertEq(balanceAfter, balanceBefore, "Self-transfer should not change balance");
        assertEq(rebaseToken.getUserInterestRate(user), rateBefore, "Self-transfer should not change rate");
        vm.stopPrank();
    }

    // ================================================================
    //         7. MULTI-USER & COMPLEX FLOW SCENARIOS
    // ================================================================

    /// @notice Full lifecycle: deposit → accrue → transfer → rate change → new deposit → redeem
    /// @dev Strategy: Exercises the most complex realistic user flow to ensure no state corruption
    function testComplexMultiUserFlow() public {
        address alice = makeAddr("alice");
        address bob = makeAddr("bob");

        // --- Alice deposits at rate 5e10 ---
        vm.startPrank(alice);
        vm.deal(alice, 2e18);
        vault.deposit{value: 2e18}();
        vm.stopPrank();

        assertEq(rebaseToken.getUserInterestRate(alice), 5e10);

        // --- Wait 12 hours ---
        vm.warp(block.timestamp + 12 hours);
        uint256 aliceBalanceMid = rebaseToken.balanceOf(alice);
        assertGt(aliceBalanceMid, 2e18, "Alice should have earned interest");

        // --- Owner decreases rate to 3e10 ---
        vm.prank(owner);
        rebaseToken.setInterestRate(3e10);

        // --- Bob deposits at the new rate 3e10 ---
        vm.startPrank(bob);
        vm.deal(bob, 2e18);
        vault.deposit{value: 2e18}();
        vm.stopPrank();

        assertEq(rebaseToken.getUserInterestRate(bob), 3e10);

        // --- Alice transfers 1e18 to Bob ---
        // Bob already holds tokens, so his rate should NOT change to Alice's rate
        vm.prank(alice);
        rebaseToken.transfer(bob, 1e18);

        assertEq(
            rebaseToken.getUserInterestRate(bob),
            3e10,
            "Bob's rate should stay at 3e10 since he already held tokens"
        );
        assertEq(rebaseToken.getUserInterestRate(alice), 5e10, "Alice's rate should remain 5e10");

        // --- Wait another day ---
        vm.warp(block.timestamp + 1 days);

        uint256 aliceFinal = rebaseToken.balanceOf(alice);
        uint256 bobFinal = rebaseToken.balanceOf(bob);

        assertGt(aliceFinal, 0, "Alice should still have tokens");
        assertGt(bobFinal, 0, "Bob should still have tokens");

        // --- Fund vault and redeem all ---
        addRewardsToVault(aliceFinal + bobFinal);

        vm.prank(alice);
        vault.redeem(type(uint256).max);

        vm.prank(bob);
        vault.redeem(type(uint256).max);

        assertEq(rebaseToken.balanceOf(alice), 0, "Alice fully redeemed");
        assertEq(rebaseToken.balanceOf(bob), 0, "Bob fully redeemed");
        assertGt(alice.balance, 0, "Alice received ETH");
        assertGt(bob.balance, 0, "Bob received ETH");
    }

    /// @notice Interest isolation: one user's actions don't affect another user's accrual
    /// @dev Strategy: Two users deposit the same amount, one redeems early, the other continues accruing
    function testInterestIsolationBetweenUsers() public {
        address alice = makeAddr("alice");
        address bob = makeAddr("bob");

        // Both deposit the same amount at the same time
        vm.prank(alice);
        vm.deal(alice, 1e18);
        vault.deposit{value: 1e18}();

        vm.prank(bob);
        vm.deal(bob, 1e18);
        vault.deposit{value: 1e18}();

        // Wait 1 day
        vm.warp(block.timestamp + 1 days);

        // Alice redeems
        uint256 aliceBalance = rebaseToken.balanceOf(alice);
        addRewardsToVault(aliceBalance);
        vm.prank(alice);
        vault.redeem(type(uint256).max);

        // Bob keeps his tokens for another day
        vm.warp(block.timestamp + 1 days);
        uint256 bobBalance = rebaseToken.balanceOf(bob);

        // Bob should have earned MORE total interest than Alice did
        assertGt(bobBalance, aliceBalance, "Bob should have more since he held longer");
    }

    // ================================================================
    //              8. VAULT EDGE CASES
    // ================================================================

    /// @notice Vault can receive ETH directly via receive()
    function testVaultReceivesETH() public {
        uint256 vaultBalanceBefore = address(vault).balance;
        addRewardsToVault(1e18);
        assertEq(address(vault).balance, vaultBalanceBefore + 1e18, "Vault should have received ETH");
    }

    /// @notice Redeem fails when recipient contract rejects ETH
    /// @dev Strategy: Deploy a contract with no receive/fallback, deposit for it, then try to redeem
    function testRedeemFailsWhenRecipientRejectsETH() public {
        // Deploy a contract that rejects ETH
        ETHRejecter rejecter = new ETHRejecter();

        // Owner grants vault role (already done in setUp, vault is the minter)
        // We deposit on behalf of the rejecter through a helper
        vm.startPrank(address(rejecter));
        vm.deal(address(rejecter), 1e18);
        vault.deposit{value: 1e18}();

        vm.expectRevert(Vault.Vault__RedeemFailed.selector);
        vault.redeem(1e18);
        vm.stopPrank();
    }

    // ================================================================
    //          9. PRECISION & BOUNDARY TESTS
    // ================================================================

    /// @notice principalBalanceOf returns stored balance (no interest), balanceOf includes interest
    /// @dev Strategy: After time passes, principalBalanceOf stays the same while balanceOf grows
    function testPrincipalVsBalanceOf() public {
        vm.startPrank(user);
        vm.deal(user, 1e18);
        vault.deposit{value: 1e18}();
        vm.stopPrank();

        // At deposit time, both should be equal
        assertEq(rebaseToken.principalBalanceOf(user), 1e18);
        assertEq(rebaseToken.balanceOf(user), 1e18);

        // After time, balanceOf grows but principalBalanceOf stays the same
        vm.warp(block.timestamp + 1 days);
        assertEq(rebaseToken.principalBalanceOf(user), 1e18, "Principal should not change with time alone");
        assertGt(
            rebaseToken.balanceOf(user),
            rebaseToken.principalBalanceOf(user),
            "balanceOf should exceed principalBalanceOf after time passes"
        );
    }

    /// @notice After minting accrued interest (via transfer), principalBalanceOf catches up
    function testPrincipalUpdatesAfterInterestMint() public {
        vm.startPrank(user);
        vm.deal(user, 1e18);
        vault.deposit{value: 1e18}();
        vm.stopPrank();

        vm.warp(block.timestamp + 1 days);
        uint256 balanceWithInterest = rebaseToken.balanceOf(user);

        // Trigger _mintAccruedInterest via a self-transfer
        vm.prank(user);
        rebaseToken.transfer(user, 0);

        // Now principal should equal the full balance (interest was minted to storage)
        assertEq(
            rebaseToken.principalBalanceOf(user),
            balanceWithInterest,
            "Principal should match balanceOf after interest is minted"
        );
    }

    /// @notice Very small deposit still accrues some interest over long periods
    function testSmallDepositAccruesInterest() public {
        uint256 smallAmount = 1e6; // 1 million wei

        vm.startPrank(user);
        vm.deal(user, smallAmount);
        vault.deposit{value: smallAmount}();
        vm.stopPrank();

        // Over 30 days, even tiny deposits should earn something
        vm.warp(block.timestamp + 30 days);
        uint256 balance = rebaseToken.balanceOf(user);
        assertGt(balance, smallAmount, "Even small deposits should accrue interest over 30 days");
    }

    /// @notice Interest accrual over a very long period (1 year) doesn't overflow
    function testLongTermInterestNoOverflow() public {
        vm.startPrank(user);
        vm.deal(user, 1e18);
        vault.deposit{value: 1e18}();
        vm.stopPrank();

        // Warp 1 year
        vm.warp(block.timestamp + 365 days);
        uint256 balance = rebaseToken.balanceOf(user);
        assertGt(balance, 1e18, "Balance should have grown over 1 year");

        // Warp 10 years total — ensure no overflow
        vm.warp(block.timestamp + 10 * 365 days);
        uint256 longTermBalance = rebaseToken.balanceOf(user);
        assertGt(longTermBalance, balance, "Balance should continue to grow over 10 years");
    }

    /// @notice balanceOf returns 0 for address with no tokens (no division by zero)
    function testBalanceOfZeroForEmptyAddress() public {
        address nobody = makeAddr("nobody");
        assertEq(rebaseToken.balanceOf(nobody), 0, "Empty address should have zero balance");
    }

    /// @notice getUserInterestRate returns 0 for address that never deposited
    function testInterestRateZeroForNewAddress() public {
        address nobody = makeAddr("nobody");
        assertEq(rebaseToken.getUserInterestRate(nobody), 0, "New address should have zero interest rate");
    }

    /// @notice Multiple sequential rate decreases work correctly
    function testMultipleSequentialRateDecreases() public {
        vm.startPrank(owner);
        rebaseToken.setInterestRate(4e10);
        assertEq(rebaseToken.getInterestRate(), 4e10);

        rebaseToken.setInterestRate(3e10);
        assertEq(rebaseToken.getInterestRate(), 3e10);

        rebaseToken.setInterestRate(1e10);
        assertEq(rebaseToken.getInterestRate(), 1e10);

        rebaseToken.setInterestRate(0);
        assertEq(rebaseToken.getInterestRate(), 0, "Rate can be decreased to zero");
        vm.stopPrank();
    }

    /// @notice After rate is set to 0, no new interest accrues for new depositors
    function testZeroRateNoInterestAccrual() public {
        // Set rate to 0
        vm.prank(owner);
        rebaseToken.setInterestRate(0);

        vm.startPrank(user);
        vm.deal(user, 1e18);
        vault.deposit{value: 1e18}();
        vm.stopPrank();

        vm.warp(block.timestamp + 365 days);
        assertEq(
            rebaseToken.balanceOf(user), 1e18, "Zero rate should produce no interest accrual for new depositors"
        );
    }
}

/// @notice Helper contract that rejects ETH — used to test Vault__RedeemFailed
contract ETHRejecter {
    // No receive() or fallback() — any ETH sent here will revert
}
