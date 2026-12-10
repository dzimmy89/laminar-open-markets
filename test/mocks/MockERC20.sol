// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.24;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// @notice Anything the mocks can mint into (every mock token implements it); the mock venues mint their output.
interface IMockMintable {
    function mint(address to, uint256 amount) external;
    function burn(address from, uint256 amount) external;
}

/// @notice Open-mint ERC-20 with configurable decimals; base of every mock token.
contract MockERC20 is ERC20, IMockMintable {
    // forge-lint: disable-next-line(screaming-snake-case-immutable)
    uint8 internal immutable _decimals; // the OpenZeppelin `decimals()` override convention

    constructor(string memory name_, string memory symbol_, uint8 decimals_) ERC20(name_, symbol_) {
        _decimals = decimals_;
    }

    function decimals() public view virtual override returns (uint8) {
        return _decimals;
    }

    function mint(address to, uint256 amount) external virtual {
        _mint(to, amount);
    }

    function burn(address from, uint256 amount) external virtual {
        _burn(from, amount);
    }
}
