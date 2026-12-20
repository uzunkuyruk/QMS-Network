// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IPriceOracle} from "../../src/interfaces/IPriceOracle.sol";

contract MockERC20 is ERC20 {
    uint8 internal immutable _dec;

    constructor(string memory name, uint8 dec) ERC20(name, name) {
        _dec = dec;
    }

    function decimals() public view override returns (uint8) {
        return _dec;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

contract MockOracle is IPriceOracle {
    mapping(bytes32 => uint256) public price;
    bool public broken;

    function set(bytes32 id, uint256 p) external {
        price[id] = p;
    }

    function setBroken(bool b) external {
        broken = b;
    }

    function getPrice(bytes32 id) external view returns (uint256, uint256) {
        require(!broken && price[id] != 0, "feed down");
        return (price[id], block.timestamp);
    }
}
