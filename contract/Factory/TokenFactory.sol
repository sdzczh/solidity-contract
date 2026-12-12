// SPDX-License-Identifier: MIT
pragma solidity ^0.8.2;

import "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// @title FactoryToken
/// @notice Minimal ERC20 deployed by TokenFactory.
contract FactoryToken is ERC20 {
    constructor(address _owner, string memory _name, string memory _symbol) ERC20(_name, _symbol) {
        _mint(_owner, 780000 * 10 ** decimals());
    }
}

/// @title TokenFactory
/// @notice Creates FactoryToken instances and records them.
contract TokenFactory {
    FactoryToken[] public tokens;

    function create(string calldata _name, string calldata _symbol) external {
        FactoryToken token = new FactoryToken(msg.sender, _name, _symbol);
        tokens.push(token);
    }

    function tokensCount() external view returns (uint256) {
        return tokens.length;
    }
}
