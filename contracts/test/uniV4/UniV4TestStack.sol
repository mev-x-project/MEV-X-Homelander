// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.24;

// PoolManager: compiled for the local test stack
import {PoolManager} from "@uniswap/v4-core/src/PoolManager.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// Settles a caller's deltas with the PoolManager: pays what it owes from `payer`, takes what it is owed
abstract contract UniV4Settlement {
	IPoolManager public immutable manager;

	constructor(IPoolManager manager_) {
		manager = manager_;
	}

	function _settleDeltas(PoolKey memory key, BalanceDelta delta, address payer, address recipient) internal {
		_settle(key.currency0, delta.amount0(), payer, recipient);
		_settle(key.currency1, delta.amount1(), payer, recipient);
	}

	function _settle(Currency currency, int128 amount, address payer, address recipient) private {
		if (amount < 0) {
			uint256 owed = uint256(uint128(-amount));
			if (currency.isAddressZero()) {
				manager.settle{value: owed}();
			} else {
				manager.sync(currency);
				if (payer == address(this)) IERC20(Currency.unwrap(currency)).transfer(address(manager), owed);
				else IERC20(Currency.unwrap(currency)).transferFrom(payer, address(manager), owed);
				manager.settle();
			}
		} else if (amount > 0) {
			manager.take(currency, recipient, uint256(uint128(amount)));
		}
	}
}

/// Test router: liquidity and exact-input swaps paid by msg.sender (native input from msg.value)
contract UniV4TestRouter is UniV4Settlement, IUnlockCallback {
	constructor(IPoolManager manager_) UniV4Settlement(manager_) {}

	receive() external payable {}

	function addLiquidity(PoolKey calldata key, int24 tickLower, int24 tickUpper, int256 liquidity) external payable {
		manager.unlock(abi.encode(msg.sender, key, true, abi.encode(ModifyLiquidityParams(tickLower, tickUpper, liquidity, 0))));
		_refund();
	}

	function swap(PoolKey calldata key, bool zeroForOne, uint256 amountIn) external payable returns (BalanceDelta delta) {
		SwapParams memory params = SwapParams(zeroForOne, -int256(amountIn), zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1);
		delta = abi.decode(manager.unlock(abi.encode(msg.sender, key, false, abi.encode(params))), (BalanceDelta));
		_refund();
	}

	function unlockCallback(bytes calldata data) external returns (bytes memory) {
		require(msg.sender == address(manager), "not manager");
		(address payer, PoolKey memory key, bool liquidity, bytes memory params) = abi.decode(data, (address, PoolKey, bool, bytes));
		BalanceDelta delta;
		if (liquidity) (delta, ) = manager.modifyLiquidity(key, abi.decode(params, (ModifyLiquidityParams)), "");
		else delta = manager.swap(key, abi.decode(params, (SwapParams)), "");
		_settleDeltas(key, delta, payer, payer);
		return abi.encode(delta);
	}

	function _refund() private {
		if (address(this).balance > 0) payable(msg.sender).transfer(address(this).balance);
	}
}

interface IWETH {
	function deposit() external payable;
	function withdraw(uint256 amount) external;
}

/// Stand-in for the MEV-X Executor on Uniswap V4. The route is abi.encode(Mode, PoolKey, zeroForOne, profit): swaps
/// amountIn on the pool inside the user's unlock and pays `profit` of profitToken from its own balance to the recipient.
/// The swap step follows the live executor (Callbacks.unlockCallback): swap, take the output (native is wrapped to
/// WETH), try settle(), sync the input currency, pay it (native unwrapped from WETH, then settle{value}), try settle().
/// `setCallout` makes the next route call a contract first, standing for third-party code the route reaches (a token
/// callback, a foreign hook on a route pool)
contract MockUniV4Executor {
	enum Mode {
		Execute,
		NotExecuted,
		Revert,
		BurnGas
	}

	IPoolManager public immutable manager;
	IWETH public immutable weth;
	address public callout;
	bytes public calloutData;

	constructor(IPoolManager manager_, IWETH weth_) {
		manager = manager_;
		weth = weth_;
	}

	receive() external payable {}

	function setCallout(address target, bytes calldata data) external {
		callout = target;
		calloutData = data;
	}

	function executeRouteWithStatus(
		bytes calldata encodedRoute,
		address[] memory,
		uint256 amountIn,
		address profitToken,
		address profitRecipient
	) external returns (bool, uint8) {
		(Mode mode, PoolKey memory key, bool zeroForOne, uint256 profit) = abi.decode(encodedRoute, (Mode, PoolKey, bool, uint256));
		if (mode == Mode.NotExecuted) return (false, 7);
		if (mode == Mode.Revert) revert("executor failure");
		if (mode == Mode.BurnGas) {
			uint256 x;
			while (gasleft() > 1000) x = uint256(keccak256(abi.encode(x)));
		}
		if (callout != address(0)) {
			address target = callout;
			callout = address(0);
			(bool ok, bytes memory ret) = target.call(calloutData);
			if (!ok) {
				assembly {
					revert(add(ret, 32), mload(ret))
				}
			}
		}
		if (amountIn > 0) _swapStep(key, zeroForOne, amountIn);
		if (profit > 0) {
			if (profitToken == address(0)) payable(profitRecipient).transfer(profit);
			else IERC20(profitToken).transfer(profitRecipient, profit);
		}
		return (true, 0);
	}

	function _swapStep(PoolKey memory key, bool zeroForOne, uint256 amountIn) private {
		SwapParams memory params = SwapParams(zeroForOne, -int256(amountIn), zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1);
		BalanceDelta delta = manager.swap(key, params, "");
		(Currency give, Currency receive_) = zeroForOne ? (key.currency0, key.currency1) : (key.currency1, key.currency0);
		uint256 toGive = uint256(uint128(-(zeroForOne ? delta.amount0() : delta.amount1())));
		uint256 toReceive = uint256(uint128(zeroForOne ? delta.amount1() : delta.amount0()));
		manager.take(receive_, address(this), toReceive);
		if (receive_.isAddressZero()) weth.deposit{value: toReceive}();
		try manager.settle() {} catch {}
		manager.sync(give);
		if (give.isAddressZero()) {
			weth.withdraw(toGive);
			manager.settle{value: toGive}();
		} else {
			IERC20(Currency.unwrap(give)).transfer(address(manager), toGive);
		}
		try manager.settle() {} catch {}
	}
}

/// Third-party code that swaps on a pool as itself while the pool manager is unlocked, paying from its own balance
contract UniV4DirectSwapper is UniV4Settlement {
	constructor(IPoolManager manager_) UniV4Settlement(manager_) {}

	receive() external payable {}

	function swapNow(PoolKey calldata key, bool zeroForOne, uint256 amountIn) external {
		SwapParams memory params = SwapParams(zeroForOne, -int256(amountIn), zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1);
		_settleDeltas(key, manager.swap(key, params, ""), address(this), address(this));
	}
}

/// Router that keeps a currency synced across its swaps, the way a caller that transfers its input ahead of the swap
/// settles: sync, pay (before or after the swaps), swap on every pool, one settle() at the end.
/// `hold` is the currency kept synced: the input (address(0) here means "the input"), or another token, in which case the
/// input is paid atomically first and `extra` of `hold` is paid and taken back around the swaps
contract UniV4SyncHoldingRouter is IUnlockCallback {
	IPoolManager public immutable manager;

	struct Order {
		PoolKey[] keys;
		bool zeroForOne;
		uint256 amountIn;
		bool payBefore;
		uint256 extra;
		address hold;
	}

	constructor(IPoolManager manager_) {
		manager = manager_;
	}

	receive() external payable {}

	function swap(Order calldata order) external payable {
		manager.unlock(abi.encode(msg.sender, order));
		if (address(this).balance > 0) payable(msg.sender).transfer(address(this).balance);
	}

	function unlockCallback(bytes calldata data) external returns (bytes memory) {
		require(msg.sender == address(manager), "not manager");
		(address payer, Order memory o) = abi.decode(data, (address, Order));
		Currency input = o.zeroForOne ? o.keys[0].currency0 : o.keys[0].currency1;
		uint256 total = o.amountIn * o.keys.length;
		Currency hold = o.hold == address(0) ? input : Currency.wrap(o.hold);
		uint256 owed = o.extra;
		if (Currency.unwrap(hold) == Currency.unwrap(input)) owed += total;
		else _payNow(input, payer, total);

		manager.sync(hold);
		if (o.payBefore) _transfer(hold, payer, owed);
		for (uint256 i; i < o.keys.length; i++) {
			SwapParams memory params = SwapParams(o.zeroForOne, -int256(o.amountIn), o.zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1);
			BalanceDelta delta = manager.swap(o.keys[i], params, "");
			int128 out = o.zeroForOne ? delta.amount1() : delta.amount0();
			manager.take(o.zeroForOne ? o.keys[i].currency1 : o.keys[i].currency0, payer, uint256(uint128(out)));
		}
		if (!o.payBefore) _transfer(hold, payer, owed);
		uint256 paid = hold.isAddressZero() ? manager.settle{value: owed}() : manager.settle();
		require(paid == owed, "credited a different amount");
		if (o.extra != 0) manager.take(hold, payer, o.extra);
		return "";
	}

	function _payNow(Currency currency, address payer, uint256 amount) private {
		manager.sync(currency);
		_transfer(currency, payer, amount);
		if (currency.isAddressZero()) manager.settle{value: amount}();
		else manager.settle();
	}

	function _transfer(Currency currency, address payer, uint256 amount) private {
		if (!currency.isAddressZero()) IERC20(Currency.unwrap(currency)).transferFrom(payer, address(manager), amount);
	}
}
