// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.24;

import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

/// @title LaminarFeeCollector
/// @notice The protocol fee receiver of Open Markets. The receiver address is frozen in the `ProtocolConfig` forever
///         (phase 0 finding 5), so it points here and the owner (a Laminar Safe) can be rotated. Fees arrive as EVK
///         vault shares of each market; the owner sweeps them. This key reaches Laminar's own revenue only: it has no
///         power over any market, escrow vault or user position.
contract LaminarFeeCollector is Ownable2Step {
    using SafeERC20 for IERC20;

    event Swept(address indexed token, address indexed to, uint256 amount);

    error RenounceDisabled();

    constructor(address owner_) Ownable(owner_) {}

    /// @notice Send `amount` of `token` (a market's vault shares, or any token) held here to `to`.
    function sweep(IERC20 token, address to, uint256 amount) external onlyOwner {
        token.safeTransfer(to, amount);
        emit Swept(address(token), to, amount);
    }

    /// @notice Disabled: the receiver is frozen in `ProtocolConfig`, so an ownerless collector would lock every
    ///         protocol fee share here forever. Rotate the owner with `transferOwnership` instead (OM-R1 I-4).
    function renounceOwnership() public view override onlyOwner {
        revert RenounceDisabled();
    }
}
