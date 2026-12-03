// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {ERC4626, ERC20, IERC20} from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {EIP712} from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";

import {IHooks} from "v4-core/interfaces/IHooks.sol";
import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "v4-core/interfaces/callback/IUnlockCallback.sol";
import {Hooks} from "v4-core/libraries/Hooks.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/types/PoolId.sol";
import {Currency} from "v4-core/types/Currency.sol";
import {BalanceDelta} from "v4-core/types/BalanceDelta.sol";
import {BeforeSwapDelta, toBeforeSwapDelta} from "v4-core/types/BeforeSwapDelta.sol";
import {ModifyLiquidityParams, SwapParams} from "v4-core/types/PoolOperation.sol";

/// @title PropiumVault
/// @notice One contract is both the ERC-4626 vault (asset = USDC) and the Uniswap v4 hook that owns all pool
/// liquidity. Each swap is priced at the signed HyperCore mid plus the expected hedge slippage for that size,
/// an inventory skew and a fee. Hard limits (max inventory, max net delta, staleness) are enforced here.
/// v1 reads a signed price feed; the HyperCore read precompile and keeper lane replace it after Elysium's upgrade.
contract PropiumVault is ERC4626, IHooks, IUnlockCallback, Ownable2Step, EIP712, ReentrancyGuardTransient {
    using SafeERC20 for IERC20;
    using PoolIdLibrary for PoolKey;

    // ---------------------------------------------------------------- types

    /// @dev Signed by the feed signer. `mid` is USD per 1 HYPE with 18 decimals. `slipBps` are hundredths of a
    /// basis point (1 = 0.01 bp) of hedge slippage at each `sizeUsd` (whole USD), increasing sizes.
    struct PriceUpdate {
        uint64 coreHeight;
        uint64 timestamp;
        uint128 mid;
        uint64[4] sizeUsd;
        uint32[4] slipBps;
    }

    struct Params {
        uint16 feeBps; // fee in basis points
        uint16 skewBps; // skew at full inventory, basis points
        uint32 maxAge; // seconds a price update stays valid
        uint128 maxInventory; // |HYPE inventory| cap, HYPE wei
        uint128 maxNetDelta; // |inventory - hedged| cap, HYPE wei
        uint128 hedgeThreshold; // |net delta| that emits one hedge intent, HYPE wei
        uint16 hedgeLimitBps; // price limit on each hedge order, basis points from mid
    }

    // Hard caps the owner cannot exceed.
    uint16 public constant MAX_FEE_BPS = 100;
    uint16 public constant MAX_SKEW_BPS = 200;
    uint32 public constant MAX_AGE_CAP = 60;
    uint16 public constant MAX_HEDGE_LIMIT_BPS = 300;

    bytes32 private constant PRICE_TYPEHASH = keccak256(
        "PriceUpdate(uint64 coreHeight,uint64 timestamp,uint128 mid,uint64[4] sizeUsd,uint32[4] slipBps)"
    );

    // ---------------------------------------------------------------- state

    IPoolManager public immutable poolManager;
    IERC20 public immutable hype; // wrapped HYPE (ERC-20)
    uint256 private immutable hypeUnit; // 10**hype decimals
    uint256 private immutable usdcUnit; // 10**usdc decimals

    address public signer;
    address public keeper;
    bool public paused;
    Params public params;

    PoolId public poolId;
    bool public poolSet;

    PriceUpdate internal _price;
    int256 public inventory; // HYPE wei taken in from swaps (+) or paid out (-)
    int256 public hedged; // HYPE-equivalent hedged on HyperCore, reported by the keeper
    uint64 public hedgeNonce;
    bool public hedgeOpen;

    // ---------------------------------------------------------------- events

    event Quote(
        PoolId indexed pool, uint256 mid, uint256 slipBps, int256 skewBps, uint256 feeBps, uint64 coreHeight, uint256 ageSec
    );
    event InventoryUpdated(PoolId indexed pool, int256 delta, int256 inventory);
    event HedgeIntent(uint64 indexed nonce, bool buy, uint256 size, uint256 priceLimit);
    event HedgeFilled(uint64 indexed nonce, int256 filled, uint256 avgPrice);
    event PriceUpdated(uint64 coreHeight, uint64 timestamp, uint128 mid);
    event Paused(address indexed who, bool paused);
    event ParamsSet(Params p);
    event SignerSet(address signer);
    event KeeperSet(address keeper);

    // ---------------------------------------------------------------- errors

    error NotPoolManager();
    error NotKeeper();
    error IsPaused();
    error WrongPool();
    error PoolAlreadySet();
    error NoOutsideLiquidity();
    error ExactOutputUnsupported();
    error BadSignature();
    error StalePrice();
    error OldPrice();
    error BadUpdate();
    error InventoryCap();
    error NetDeltaCap();
    error InsufficientLiquidity();
    error ParamOutOfRange();
    error NoHedgeOpen();
    error HookNotUsed();

    modifier onlyPoolManager() {
        if (msg.sender != address(poolManager)) revert NotPoolManager();
        _;
    }

    constructor(
        IPoolManager _poolManager,
        IERC20 _usdc,
        IERC20 _hype,
        uint8 hypeDecimals,
        address _owner,
        address _signer,
        Params memory _params
    ) ERC20("Propium Vault Share", "pvHYPE-USDC") ERC4626(_usdc) Ownable(_owner) EIP712("Propium", "1") {
        poolManager = _poolManager;
        hype = _hype;
        hypeUnit = 10 ** hypeDecimals;
        usdcUnit = 10 ** ERC20(address(_usdc)).decimals();
        signer = _signer;
        _setParams(_params);
        Hooks.validateHookPermissions(IHooks(address(this)), getHookPermissions());
    }

    function getHookPermissions() public pure returns (Hooks.Permissions memory p) {
        p.beforeInitialize = true;
        p.beforeAddLiquidity = true;
        p.beforeSwap = true;
        p.beforeSwapReturnDelta = true;
    }

    // ---------------------------------------------------------------- price feed

    function hashPrice(PriceUpdate calldata u) public view returns (bytes32) {
        return _hashTypedDataV4(
            keccak256(
                abi.encode(
                    PRICE_TYPEHASH,
                    u.coreHeight,
                    u.timestamp,
                    u.mid,
                    keccak256(abi.encodePacked(u.sizeUsd)),
                    keccak256(abi.encodePacked(u.slipBps))
                )
            )
        );
    }

    /// @notice Anyone may post a newer signed update. Swaps can also carry one in hookData.
    function pushPrice(PriceUpdate calldata u, bytes calldata sig) public {
        if (ECDSA.recover(hashPrice(u), sig) != signer) revert BadSignature();
        if (u.mid == 0 || u.timestamp > block.timestamp) revert BadUpdate();
        for (uint256 i = 1; i < 4; ++i) {
            if (u.sizeUsd[i] <= u.sizeUsd[i - 1] || u.slipBps[i] < u.slipBps[i - 1]) revert BadUpdate();
        }
        if (u.timestamp < _price.timestamp || u.coreHeight < _price.coreHeight) revert OldPrice();
        if (u.timestamp == _price.timestamp && u.coreHeight == _price.coreHeight) return; // same update, no-op
        _price = u;
        emit PriceUpdated(u.coreHeight, u.timestamp, u.mid);
    }

    function price() external view returns (PriceUpdate memory) {
        return _price;
    }

    /// @notice Fresh mid or revert. Quoting stops when data is older than maxAge.
    function freshMid() public view returns (uint256) {
        if (_price.mid == 0 || block.timestamp - _price.timestamp > params.maxAge) revert StalePrice();
        return _price.mid;
    }

    /// @notice Hedge slippage in hundredths of a bp for a trade of `usd` (whole USD), linear between points,
    /// flat below the first point, extrapolated along the last segment above the last point.
    function slippage(uint256 usd) public view returns (uint256) {
        uint64[4] memory s = _price.sizeUsd;
        uint32[4] memory b = _price.slipBps;
        if (usd <= s[0]) return b[0];
        uint256 i = 1;
        while (i < 3 && usd > s[i]) ++i;
        return b[i - 1] + (uint256(b[i] - b[i - 1]) * (usd - s[i - 1])) / (s[i] - s[i - 1]);
    }

    // ---------------------------------------------------------------- pricing

    function _hypeToUsdc(uint256 h, uint256 mid) internal view returns (uint256) {
        return Math.mulDiv(h, mid * usdcUnit, hypeUnit * 1e18);
    }

    function _usdcToHype(uint256 u, uint256 mid) internal view returns (uint256) {
        return Math.mulDiv(u, hypeUnit * 1e18, mid * usdcUnit);
    }

    /// @dev Skew in hundredths of a bp, positive when the vault is long HYPE.
    function _skew() internal view returns (int256) {
        return (int256(uint256(params.skewBps)) * 100 * inventory) / int256(uint256(params.maxInventory));
    }

    /// @notice Quote an exact-input swap. `sellHype` = user sells HYPE for USDC.
    /// @return out output amount, cost total cost in hundredths of a bp, slip, skew
    function quote(bool sellHype, uint256 amountIn)
        public
        view
        returns (uint256 out, uint256 cost, uint256 slip, int256 skew)
    {
        uint256 mid = freshMid();
        uint256 usd = (sellHype ? _hypeToUsdc(amountIn, mid) : amountIn) / usdcUnit;
        slip = slippage(usd);
        skew = _skew();
        // Selling HYPE to a long vault costs more; buying HYPE from a long vault costs less.
        int256 c = int256(slip) + int256(uint256(params.feeBps)) * 100 + (sellHype ? skew : -skew);
        cost = c < 0 ? 0 : uint256(c);
        if (cost >= 1_000_000) cost = 999_999;
        if (sellHype) out = Math.mulDiv(_hypeToUsdc(amountIn, mid), 1_000_000 - cost, 1_000_000);
        else out = _usdcToHype(Math.mulDiv(amountIn, 1_000_000, 1_000_000 + cost), mid);
    }

    // ---------------------------------------------------------------- hook

    function beforeInitialize(address, PoolKey calldata key, uint160) external onlyPoolManager returns (bytes4) {
        if (poolSet) revert PoolAlreadySet();
        bool ok = (Currency.unwrap(key.currency0) == asset() && Currency.unwrap(key.currency1) == address(hype))
            || (Currency.unwrap(key.currency1) == asset() && Currency.unwrap(key.currency0) == address(hype));
        if (!ok || address(key.hooks) != address(this)) revert WrongPool();
        poolId = key.toId();
        poolSet = true;
        return IHooks.beforeInitialize.selector;
    }

    function beforeAddLiquidity(address, PoolKey calldata, ModifyLiquidityParams calldata, bytes calldata)
        external
        view
        onlyPoolManager
        returns (bytes4)
    {
        revert NoOutsideLiquidity();
    }

    function beforeSwap(address, PoolKey calldata key, SwapParams calldata sp, bytes calldata hookData)
        external
        onlyPoolManager
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        if (paused) revert IsPaused();
        if (PoolId.unwrap(key.toId()) != PoolId.unwrap(poolId)) revert WrongPool();
        if (sp.amountSpecified >= 0) revert ExactOutputUnsupported();
        if (hookData.length > 0) {
            (PriceUpdate memory u, bytes memory sig) = abi.decode(hookData, (PriceUpdate, bytes));
            this.pushPrice(u, sig);
        }

        (Currency input, Currency output) = sp.zeroForOne ? (key.currency0, key.currency1) : (key.currency1, key.currency0);
        bool sellHype = Currency.unwrap(input) == address(hype);
        uint256 amountIn = uint256(-sp.amountSpecified);
        (uint256 out,, uint256 slip, int256 skew) = quote(sellHype, amountIn);
        if (out == 0 || _bal(IERC20(Currency.unwrap(output))) < out) revert InsufficientLiquidity();

        int256 delta = sellHype ? int256(amountIn) : -int256(out);
        _moveInventory(delta);
        emit Quote(poolId, _price.mid, slip, skew, params.feeBps, _price.coreHeight, block.timestamp - _price.timestamp);

        // Input arrives as ERC-6909 claims (the swapper settles after this call); collect() turns them into tokens.
        poolManager.mint(address(this), input.toId(), amountIn);
        uint256 claims = poolManager.balanceOf(address(this), output.toId());
        uint256 fromClaims = claims < out ? claims : out;
        if (fromClaims > 0) poolManager.burn(address(this), output.toId(), fromClaims);
        if (out > fromClaims) {
            poolManager.sync(output);
            IERC20(Currency.unwrap(output)).safeTransfer(address(poolManager), out - fromClaims);
            poolManager.settle();
        }

        // exact input: hook consumed the specified input and owes the output, so the curve swaps nothing
        return (IHooks.beforeSwap.selector, toBeforeSwapDelta(int128(-sp.amountSpecified), -int128(int256(out))), 0);
    }

    function _moveInventory(int256 delta) internal {
        int256 inv = inventory + delta;
        if (_abs(inv) > params.maxInventory) revert InventoryCap();
        int256 net = inv - hedged;
        if (_abs(net) > params.maxNetDelta) revert NetDeltaCap();
        inventory = inv;
        emit InventoryUpdated(poolId, delta, inv);
        if (!hedgeOpen && _abs(net) >= params.hedgeThreshold) {
            // One aggregated order back toward flat, with a price limit. Executed by the keeper lane (In progress).
            bool buy = net < 0;
            uint256 lim = buy
                ? Math.mulDiv(_price.mid, 10_000 + params.hedgeLimitBps, 10_000)
                : Math.mulDiv(_price.mid, 10_000 - params.hedgeLimitBps, 10_000);
            hedgeOpen = true;
            emit HedgeIntent(++hedgeNonce, buy, _abs(net), lim);
        }
    }

    /// @notice Keeper reports a HyperCore fill for the open intent. `filled` is signed HYPE wei: + bought, - sold.
    function reportHedgeFill(uint64 nonce, int256 filled, uint256 avgPrice) external {
        if (msg.sender != keeper) revert NotKeeper();
        if (!hedgeOpen || nonce != hedgeNonce) revert NoHedgeOpen();
        // A short hedge (sell) offsets a long inventory: hedged tracks the inventory it neutralises.
        hedged -= filled;
        hedgeOpen = false;
        emit HedgeFilled(nonce, filled, avgPrice);
    }

    // ---------------------------------------------------------------- claims

    /// @dev Token balance plus ERC-6909 claims held in the PoolManager.
    function _bal(IERC20 t) internal view returns (uint256) {
        return t.balanceOf(address(this)) + poolManager.balanceOf(address(this), uint256(uint160(address(t))));
    }

    /// @notice Turn claims from swaps into tokens held by the vault. Anyone may call.
    function collect() public {
        if (poolManager.balanceOf(address(this), uint256(uint160(asset()))) > 0
            || poolManager.balanceOf(address(this), uint256(uint160(address(hype)))) > 0) poolManager.unlock("");
    }

    function unlockCallback(bytes calldata) external onlyPoolManager returns (bytes memory) {
        address[2] memory ts = [asset(), address(hype)];
        for (uint256 i; i < 2; ++i) {
            uint256 c = poolManager.balanceOf(address(this), uint256(uint160(ts[i])));
            if (c == 0) continue;
            poolManager.burn(address(this), uint256(uint160(ts[i])), c);
            poolManager.take(Currency.wrap(ts[i]), address(this), c);
        }
        return "";
    }

    // ---------------------------------------------------------------- vault

    /// @notice USDC plus HYPE valued at the fresh mid. Reverts while the price is stale, so share-priced
    /// deposits and withdrawals stop with quoting. redeemProRata never needs a price.
    function totalAssets() public view override returns (uint256) {
        uint256 h = _bal(hype);
        uint256 u = _bal(IERC20(asset()));
        return h == 0 ? u : u + _hypeToUsdc(h, freshMid());
    }

    /// @notice USDC withdrawals are limited by the USDC the vault holds.
    function maxWithdraw(address owner_) public view override returns (uint256) {
        return Math.min(super.maxWithdraw(owner_), _bal(IERC20(asset())));
    }

    function maxRedeem(address owner_) public view override returns (uint256) {
        return Math.min(super.maxRedeem(owner_), convertToShares(_bal(IERC20(asset()))));
    }

    function _deposit(address caller, address receiver, uint256 assets, uint256 shares) internal override {
        if (paused) revert IsPaused();
        super._deposit(caller, receiver, assets, shares);
    }

    function _withdraw(address caller, address receiver, address owner_, uint256 assets, uint256 shares)
        internal
        override
    {
        collect();
        super._withdraw(caller, receiver, owner_, assets, shares);
    }

    /// @notice Deposit HYPE, valued at the fresh mid, for shares.
    function depositHype(uint256 amount, address receiver) external nonReentrant returns (uint256 shares) {
        if (paused) revert IsPaused();
        uint256 value = _hypeToUsdc(amount, freshMid());
        shares = previewDeposit(value);
        if (shares == 0) revert BadUpdate();
        hype.safeTransferFrom(msg.sender, address(this), amount);
        _mint(receiver, shares);
        emit Deposit(msg.sender, receiver, value, shares);
    }

    /// @notice Burn shares for a pro-rata slice of both tokens. Works while paused or stale.
    function redeemProRata(uint256 shares, address receiver, address owner_)
        external
        nonReentrant
        returns (uint256 usdcOut, uint256 hypeOut)
    {
        if (msg.sender != owner_) _spendAllowance(owner_, msg.sender, shares);
        collect();
        uint256 supply = totalSupply();
        usdcOut = Math.mulDiv(IERC20(asset()).balanceOf(address(this)), shares, supply);
        hypeOut = Math.mulDiv(hype.balanceOf(address(this)), shares, supply);
        _burn(owner_, shares);
        if (usdcOut > 0) IERC20(asset()).safeTransfer(receiver, usdcOut);
        if (hypeOut > 0) hype.safeTransfer(receiver, hypeOut);
    }

    /// @notice NAV per share in USDC units per 1e18 shares (share decimals = USDC decimals + offset).
    function navPerShare() external view returns (uint256) {
        uint256 s = totalSupply();
        return s == 0 ? 10 ** decimals() : Math.mulDiv(totalAssets(), 10 ** decimals(), s);
    }

    function netDelta() external view returns (int256) {
        return inventory - hedged;
    }

    function _decimalsOffset() internal pure override returns (uint8) {
        return 6; // inflation-attack guard
    }

    // ---------------------------------------------------------------- admin (owner = multisig)

    function setParams(Params calldata p) external onlyOwner {
        _setParams(p);
    }

    function _setParams(Params memory p) internal {
        if (
            p.feeBps > MAX_FEE_BPS || p.skewBps > MAX_SKEW_BPS || p.maxAge == 0 || p.maxAge > MAX_AGE_CAP
                || p.maxInventory == 0 || p.maxNetDelta == 0 || p.hedgeThreshold == 0
                || p.hedgeLimitBps > MAX_HEDGE_LIMIT_BPS
        ) revert ParamOutOfRange();
        params = p;
        emit ParamsSet(p);
    }

    function setSigner(address s) external onlyOwner {
        signer = s;
        emit SignerSet(s);
    }

    function setKeeper(address k) external onlyOwner {
        keeper = k;
        emit KeeperSet(k);
    }

    function setPaused(bool p) external onlyOwner {
        paused = p;
        emit Paused(msg.sender, p);
    }

    function _abs(int256 x) internal pure returns (uint256) {
        return uint256(x < 0 ? -x : x);
    }

    // ---------------------------------------------------------------- unused hooks (flags off)

    function afterInitialize(address, PoolKey calldata, uint160, int24) external pure returns (bytes4) {
        revert HookNotUsed();
    }

    function afterAddLiquidity(address, PoolKey calldata, ModifyLiquidityParams calldata, BalanceDelta, BalanceDelta, bytes calldata)
        external
        pure
        returns (bytes4, BalanceDelta)
    {
        revert HookNotUsed();
    }

    function beforeRemoveLiquidity(address, PoolKey calldata, ModifyLiquidityParams calldata, bytes calldata)
        external
        pure
        returns (bytes4)
    {
        revert HookNotUsed();
    }

    function afterRemoveLiquidity(address, PoolKey calldata, ModifyLiquidityParams calldata, BalanceDelta, BalanceDelta, bytes calldata)
        external
        pure
        returns (bytes4, BalanceDelta)
    {
        revert HookNotUsed();
    }

    function afterSwap(address, PoolKey calldata, SwapParams calldata, BalanceDelta, bytes calldata)
        external
        pure
        returns (bytes4, int128)
    {
        revert HookNotUsed();
    }

    function beforeDonate(address, PoolKey calldata, uint256, uint256, bytes calldata) external pure returns (bytes4) {
        revert HookNotUsed();
    }

    function afterDonate(address, PoolKey calldata, uint256, uint256, bytes calldata) external pure returns (bytes4) {
        revert HookNotUsed();
    }
}
