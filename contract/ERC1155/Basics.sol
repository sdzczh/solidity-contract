pragma solidity ^0.8.13;
// SPDX-License-Identifier: MIT

import "@openzeppelin/contracts/token/ERC1155/ERC1155.sol";
import "@openzeppelin/contracts/access/Ownable.sol";
contract BasicERC1155 is ERC1155, Ownable {

    string public _uri = "ipfs://";

    string public name;
    string public symbol;

    constructor() ERC1155(_uri) {
        setURI(_uri);
        name = "Basic ERC1155";
        symbol = "B1155";
    }

    function mint() public {
        _mint(msg.sender, 1, 1, "");
    }

    function setURI(string memory URI) public onlyOwner {
        _setURI(URI);
    }

}