// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.24;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

contract TestWETH is ERC20 {
	constructor() ERC20("WETH", "WETH") {}

	receive() external payable {
		deposit();
	}

	function deposit() public payable {
		_mint(msg.sender, msg.value);
	}

	function withdraw(uint256 amount) external {
		_burn(msg.sender, amount);
		payable(msg.sender).transfer(amount);
	}
}
