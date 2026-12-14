// SPDX-License-Identifier: MIT
pragma solidity ^0.8.23;

import { Test } from "forge-std/Test.sol";
import { RhinestoneModuleKit, ModuleKitHelpers, AccountInstance } from "modulekit/ModuleKit.sol";
import { MODULE_TYPE_EXECUTOR } from "modulekit/accounts/common/interfaces/IERC7579Module.sol";
import { Execution } from "modulekit/accounts/erc7579/lib/ExecutionLib.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { ERC1967Proxy } from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import { TargetRegistry } from "src/registry/TargetRegistry.sol";
import { GuardedExecModuleUpgradeable } from "src/module/GuardedExecModuleUpgradeable.sol";

/// @notice Aave v3 Pool calls used by this test
interface IAaveV3Pool {
    function supply(address asset, uint256 amount, address onBehalfOf, uint16 referral) external;
    function borrow(
        address asset,
        uint256 amount,
        uint256 interestRateMode,
        uint16 referral,
        address onBehalfOf
    )
        external;
    function getReserveVariableDebtToken(address asset) external view returns (address);
}

/// @notice Aave v3 variable debt token calls used by this test
interface IAaveV3DebtToken {
    function approveDelegation(address delegatee, uint256 amount) external;
    function borrowAllowance(address fromUser, address toUser) external view returns (uint256);
    function balanceOf(address user) external view returns (uint256);
}

/**
 * @title GuardedExecModuleAaveV3DelegationForkTest
 * @notice Base fork test of the approveDelegation grantee check against the live Aave v3 USDC
 *         variable debt token. Proves that a credit delegation lets the delegatee borrow against
 *         the smart account's collateral and keep the funds, and that the module only lets a
 *         session key delegate to the Adapter. Skipped unless BASE_RPC_URL is set.
 */
contract GuardedExecModuleAaveV3DelegationForkTest is RhinestoneModuleKit, Test {
    using ModuleKitHelpers for *;

    address internal constant POOL = 0xA238Dd80C259a72e81d7e4664a9801593F98d1c5;
    address internal constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    address internal constant WETH = 0x4200000000000000000000000000000000000006;
    address internal constant VDEBT_USDC = 0x59dca05b6c26dbd64b5381374aAaC5CD05644C28;
    address internal constant ADAPTER = 0xaffD3c3cD06cf499deddf78b26868018A93f2C31;
    uint256 internal constant FORK_BLOCK = 66_034_488;

    uint256 internal constant COLLATERAL = 1 ether;
    uint256 internal constant BORROW = 500e6;

    AccountInstance internal instance;
    GuardedExecModuleUpgradeable internal guardedModule;
    address internal account;
    address internal attacker = makeAddr("attacker");

    function setUp() public {
        string memory rpc = vm.envOr("BASE_RPC_URL", string(""));
        if (bytes(rpc).length == 0) {
            vm.skip(true);
            return;
        }
        vm.createSelectFork(rpc, FORK_BLOCK);
        init();
        assertEq(IAaveV3Pool(POOL).getReserveVariableDebtToken(USDC), VDEBT_USDC, "USDC debt token");

        address owner = makeAddr("owner");
        TargetRegistry registry = new TargetRegistry(owner);
        address[] memory targets = new address[](1);
        bytes4[] memory selectors = new bytes4[](1);
        (targets[0], selectors[0]) = (VDEBT_USDC, IAaveV3DebtToken.approveDelegation.selector);
        vm.prank(owner);
        registry.addToWhitelist(targets, selectors);

        GuardedExecModuleUpgradeable implementation = new GuardedExecModuleUpgradeable(ADAPTER);
        guardedModule = GuardedExecModuleUpgradeable(
            address(
                new ERC1967Proxy(
                    address(implementation),
                    abi.encodeCall(
                        GuardedExecModuleUpgradeable.initialize, (address(registry), owner)
                    )
                )
            )
        );

        instance = makeAccountInstance("AaveV3DelegationForkAccount");
        account = address(instance.account);
        instance.installModule({
            moduleTypeId: MODULE_TYPE_EXECUTOR, module: address(guardedModule), data: ""
        });

        // Collateral the account already holds on Aave, as a Zyfai Safe lending there would.
        deal(WETH, account, COLLATERAL);
        vm.startPrank(account);
        IERC20(WETH).approve(POOL, COLLATERAL);
        IAaveV3Pool(POOL).supply(WETH, COLLATERAL, account, 0);
        vm.stopPrank();
    }

    /**
     * @notice Test: against the real debt token, a delegation lets the delegatee borrow against
     *         the account's collateral: the debt lands on the account, the USDC on the delegatee
     */
    function test_Fork_DelegationLetsTheDelegateeBorrowAgainstTheAccount() public {
        vm.prank(account);
        IAaveV3DebtToken(VDEBT_USDC).approveDelegation(attacker, BORROW);

        vm.prank(attacker);
        IAaveV3Pool(POOL).borrow(USDC, BORROW, 2, 0, account);

        assertEq(IERC20(USDC).balanceOf(attacker), BORROW, "delegatee holds the borrowed USDC");
        assertApproxEqAbs(
            IAaveV3DebtToken(VDEBT_USDC).balanceOf(account), BORROW, 1, "debt is on the account"
        );
    }

    /**
     * @notice Test: a session key cannot delegate the account's credit to anyone but the Adapter
     */
    function test_Fork_ApproveDelegationToNonAdapterReverts() public {
        vm.prank(account);
        vm.expectRevert(
            abi.encodeWithSelector(
                GuardedExecModuleUpgradeable.UnauthorizedAuthorizationGrant.selector,
                VDEBT_USDC,
                attacker
            )
        );
        guardedModule.executeGuardedBatch(_single(_delegate(attacker, BORROW)));

        assertEq(
            IAaveV3DebtToken(VDEBT_USDC).borrowAllowance(account, attacker), 0, "no delegation"
        );
        vm.prank(attacker);
        vm.expectRevert();
        IAaveV3Pool(POOL).borrow(USDC, BORROW, 2, 0, account);
    }

    /**
     * @notice Test: a session key can delegate the account's credit to the Adapter
     */
    function test_Fork_ApproveDelegationToAdapterSucceeds() public {
        vm.prank(account);
        guardedModule.executeGuardedBatch(_single(_delegate(ADAPTER, BORROW)));

        assertEq(
            IAaveV3DebtToken(VDEBT_USDC).borrowAllowance(account, ADAPTER),
            BORROW,
            "Adapter delegated on the real debt token"
        );
    }

    /**
     * @notice Test: a session key can clear a stale delegation to any address
     */
    function test_Fork_ClearStaleDelegationSucceeds() public {
        vm.prank(account);
        IAaveV3DebtToken(VDEBT_USDC).approveDelegation(attacker, BORROW);

        vm.prank(account);
        guardedModule.executeGuardedBatch(_single(_delegate(attacker, 0)));

        assertEq(
            IAaveV3DebtToken(VDEBT_USDC).borrowAllowance(account, attacker),
            0,
            "stale delegation cleared"
        );
    }

    function _delegate(address delegatee, uint256 amount) internal pure returns (Execution memory) {
        return Execution({
            target: VDEBT_USDC,
            value: 0,
            callData: abi.encodeCall(IAaveV3DebtToken.approveDelegation, (delegatee, amount))
        });
    }

    function _single(Execution memory execution) internal pure returns (Execution[] memory e) {
        e = new Execution[](1);
        e[0] = execution;
    }
}
