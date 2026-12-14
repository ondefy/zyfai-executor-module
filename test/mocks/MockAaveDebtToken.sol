// SPDX-License-Identifier: MIT
pragma solidity ^0.8.23;

/**
 * @title MockAaveDebtToken
 * @notice Minimal Aave v3 debt token mock exposing only credit delegation, used to test the
 *         GuardedExecModule authorization-grant validation.
 */
contract MockAaveDebtToken {
    /// @notice borrowAllowance[delegator][delegatee]
    mapping(address => mapping(address => uint256)) public borrowAllowance;

    function approveDelegation(address delegatee, uint256 amount) external {
        borrowAllowance[msg.sender][delegatee] = amount;
    }
}
