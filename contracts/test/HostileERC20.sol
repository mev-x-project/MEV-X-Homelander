// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.24;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// Once armed, balanceOf called by `bombCaller` burns all gas in frames poorer than `maxGas` (the executor inside the
/// backrun budget), and behaves normally in richer ones (the caller's and the hook's own frames)
contract GasBombERC20 is ERC20 {
	address public bombCaller;
	uint256 public maxGas;

	constructor() ERC20("BOMB", "BOMB") {}

	function mint(address to, uint256 amount) external {
		_mint(to, amount);
	}

	function arm(address bombCaller_, uint256 maxGas_) external {
		bombCaller = bombCaller_;
		maxGas = maxGas_;
	}

	function balanceOf(address account) public view override returns (uint256) {
		if (msg.sender == bombCaller && gasleft() < maxGas) {
			uint256 x;
			while (true) x = uint256(keccak256(abi.encode(x)));
		}
		return super.balanceOf(account);
	}
}

/// Burns 1% of every transfer
contract FeeOnTransferERC20 is ERC20 {
	constructor() ERC20("FOT", "FOT") {}

	function mint(address to, uint256 amount) external {
		_mint(to, amount);
	}

	function _transfer(address from, address to, uint256 amount) internal override {
		uint256 fee = amount / 100;
		super._transfer(from, to, amount - fee);
		if (fee != 0) _burn(from, fee);
	}
}
