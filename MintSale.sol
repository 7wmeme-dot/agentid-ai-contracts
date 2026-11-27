// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "./vendor/openzeppelin/token/ERC20/IERC20.sol";
import {SafeERC20} from "./vendor/openzeppelin/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "./vendor/openzeppelin/utils/ReentrancyGuard.sol";
import {IPancakePair, PancakeMath} from "./interfaces/IPancake.sol";
import {MintToken} from "./MintToken.sol";
import {BurnMath} from "./libraries/BurnMath.sol";

interface IAgentRegistry {
    function ownerOf(uint256 tokenId) external view returns (address);
    function handleOf(address owner) external view returns (string memory);
}

interface IWrappedBNB {
    function deposit() external payable;
    function withdraw(uint256 amount) external;
}

/// @title MintSale
/// @notice MINT 铸造盘：Agent ID 持有者按价格阶梯铸造；前 1 万份每份 50M 给买家、40M 进池，
///         支付额 80% 进底池、20% 按推荐等级分给推荐人与营销；
///         第 1 万份自动开池（LP 烧死），开池后继续按池价铸造并带 80% 加池；
///         市值低于累计铸造额时燃烧池中代币托价。
/// @dev 推荐规则（本合约相对 AIC 模板的改动）：
///      1. 每笔支付 20% 分账：普通 5%/15%、白银 10%/10%、黄金 15%/5%（推荐人/营销）；
///      2. 推荐人在被推荐人“首次付费 mint”时一性绑定，不可改；推荐人必须自己 mint 过；
///      3. 被邀请人终生累计 ≥10 份计 1 个有效邀请（只计一次）；≥10 人升白银，≥100 人升黄金；
///      4. 被邀请人每 mint 1 份，推荐人额度 +1（按份无限累计）。
contract MintSale is ReentrancyGuard {
    using SafeERC20 for IERC20;

    uint256 public constant TOTAL_SHARES = 4_440_000;
    uint256 public constant MAX_SUPPLY = 444_000_000_000_000 ether;
    uint256 public constant PROD_BASE_PRICE = 0.002 ether;
    uint256 public constant USER_SHARE = 50_000_000 ether;
    uint256 public constant POOL_SHARE = 40_000_000 ether;

    uint256 public constant MINT_PRICE_BPS = 10_000;
    uint256 public constant FLOOR_BPS = 10_000;
    uint256 public constant BURN_BUDGET_BPS = 10_000;
    uint256 public constant RISE_WINDOW = 1 hours;
    uint256 public constant RISE_CAP_BPS = 500;
    uint256 public constant POOL_FLOOR_BPS = 3_500;
    uint256 public constant TAX_SWAP_BPS = 10;

    uint256 public constant BASE_PER_ID = 10;
    uint256 public constant MAX_PER_TX = 10;

    /// @notice 每笔支付进底池的比例（80%）
    uint256 public constant POOL_BPS = 8_000;
    /// @notice 每笔支付用于推荐 + 营销的比例（20%）
    uint256 public constant REWARD_BPS = 2_000;
    uint256 public constant REF_BPS_BASE = 500;   // 5%
    uint256 public constant REF_BPS_SILVER = 1_000; // 10%
    uint256 public constant REF_BPS_GOLD = 1_500;   // 15%
    uint256 public constant SILVER_AT = 10;   // 有效邀请数
    uint256 public constant GOLD_AT = 100;    // 有效邀请数
    uint256 public constant REBATE_GAS = 50_000;

    address public constant DEAD = 0x000000000000000000000000000000000000dEaD;

    MintToken public immutable token;
    IPancakePair public immutable pair;
    address public immutable wbnb;
    IAgentRegistry public immutable registrar;
    /// @notice 项目方营销钱包（只收钱，无管理权限）：铸造 20% 分账 + 交易税换出的 BNB 都进这里
    address public immutable marketing;
    address public immutable admin;
    uint256 public immutable swapFeeBps;

    /// @notice 开池份数（正式版 10,000；测试版可调小）
    uint256 public immutable openAt;
    uint256 public immutable basePrice;
    uint256 public immutable openBnb;
    uint256 public immutable openTokens;
    bool private immutable _bnbIs0;

    uint256 public totalMinted;
    uint256 public totalPaid;
    bool public paused = true;
    bool public renounced;

    uint256 public pendingBnb;
    uint256 public pendingTokens;
    uint256 public openedTime;
    uint256 public lastTaxSwapBlock;

    /// @notice 每个 Agent ID 已铸份数
    mapping(uint256 => uint256) public mintedCount;
    /// @notice 每个 Agent ID 的邀请额度
    mapping(uint256 => uint256) public extraQuota;
    /// @notice 地址是否完成过首次付费 mint
    mapping(address => bool) public paidOnce;

    /// @notice 被推荐人 -> 推荐人地址（首次付费 mint 一次性绑定）
    mapping(address => address) public referrerOf;
    /// @notice 被推荐人 -> 绑定时的推荐人 Agent ID（用于加额度）
    mapping(address => uint256) public referrerIdOf;
    /// @notice 被推荐人终生累计 mint 份数
    mapping(address => uint256) public inviteShares;
    /// @notice 每个被邀请人已经给推荐人算过的额度（按 pairs，2 份 = 1）
    mapping(address => uint256) public quotaCredited;
    /// @notice 该被邀请人是否已计为 1 个有效邀请
    mapping(address => bool) public inviteCounted;
    /// @notice 推荐人地址 -> 有效邀请数
    mapping(address => uint256) public validInvites;

    mapping(address => bool) public unblockable;
    mapping(address => uint256) public owedOf;
    uint256 public totalOwed;

    // 限速窗口：起点时间 + 起点储备打包一个槽
    uint40 public riseWindowStart;
    uint104 public riseWindowU;
    uint112 public riseWindowT;

    event PausedSet(bool paused);
    event Renounced();
    event Minted(
        address indexed minter,
        uint256 indexed agentTokenId,
        uint256 firstSerial,
        uint256 shares,
        uint256 paid,
        address indexed referrer,
        uint256 referrerPaid,
        uint256 marketingPaid
    );
    event ReferralBound(address indexed invitee, address indexed referrer, uint256 indexed referrerId);
    event InviteQuota(address indexed referrer, address indexed invitee, uint256 quotaAdded, uint256 totalQuota);
    event LevelUp(address indexed referrer, uint256 level, uint256 validInvites);
    event Opened(uint256 bnbIn, uint256 tokensIn, uint256 lp);
    event EarlyOpened(uint256 shares);
    event PoolBurned(uint256 atShare, uint256 amount);
    event RiseWindowReset(uint256 start, uint256 bnbReserve, uint256 tokenReserve);
    event TaxSwapped(uint256 tokensIn, uint256 bnbOut);
    event TaxSwapFailed(bytes reason);
    event OwedClaimed(address indexed user, uint256 amount);
    event PayoutOwed(address indexed to, uint256 amount);
    event PoolBlocked(address indexed pool, bool blocked);
    event BlocksDisabled();

    error NotAdmin();
    error AdminRenounced();
    error Paused();
    error BadShares();
    error SoldOut();
    error NoAgent();
    error Quota();
    error OverMaxCost();
    error BadPayment();
    error RefundFailed();
    error PayoutFailed();
    error NotOpen();
    error NothingToSwap();
    error SwappedThisBlock();
    error OnlySelf();
    error ZeroAddress();
    error CannotOpenEarly();
    error NothingOwed();
    error NotBlockable();
    error BadConfig();
    error Expired();
    error BadStart();
    error MinTokens();

    struct Config {
        address token;
        address registrar;
        address marketing;
        address admin;
        address wbnb;
        uint256 swapFeeBps;
        address[] unblockable;
        /// @dev 正式版填 1；测试版填 1000 等（必须整除 0.002 ether）
        uint256 priceDiv;
        /// @dev 正式版 10,000；测试版可调小（必须 ≤10,000）
        uint256 openAt;
    }

    constructor(Config memory c) {
        if (
            c.token == address(0) || c.registrar == address(0) || c.marketing == address(0)
                || c.admin == address(0) || c.wbnb == address(0)
        ) revert ZeroAddress();
        token = MintToken(c.token);
        if (token.wbnb() != c.wbnb) revert BadPayment();
        pair = IPancakePair(token.pair());
        wbnb = c.wbnb;
        registrar = IAgentRegistry(c.registrar);
        marketing = c.marketing;
        admin = c.admin;
        swapFeeBps = c.swapFeeBps;
        if (c.swapFeeBps >= 10_000) revert BadConfig();

        if (c.priceDiv == 0 || PROD_BASE_PRICE % c.priceDiv != 0 || (PROD_BASE_PRICE / c.priceDiv) % 100 != 0) {
            revert BadConfig();
        }
        uint256 perSharePool = (PROD_BASE_PRICE * POOL_BPS) / 10_000;
        if (perSharePool % c.priceDiv != 0) revert BadConfig();
        if (c.openAt == 0 || c.openAt > 10_000) revert BadConfig();

        basePrice = PROD_BASE_PRICE / c.priceDiv;
        openAt = c.openAt;
        openTokens = c.openAt * POOL_SHARE;
        openBnb = (perSharePool / c.priceDiv) * c.openAt;
        if (openBnb == 0) revert BadConfig();

        _bnbIs0 = pair.token0() == c.wbnb;
        for (uint256 i; i < c.unblockable.length; i++) {
            unblockable[c.unblockable[i]] = true;
        }
    }

    receive() external payable {
        if (msg.sender != wbnb) revert BadPayment();
    }

    // ---------------------------------------------------------------------
    // 视图
    // ---------------------------------------------------------------------

    function priceUnits(uint256 n) public pure returns (uint256) {
        if (n <= 10_000) return 100;
        if (n <= 20_000) return 110 + 10 * ((n - 10_001) / 1_000);
        if (n <= 100_000) return 210 + 2 * ((n - 20_001) / 1_000);
        if (n <= 1_000_000) return 370 + 2 * ((n - 100_001) / 10_000);
        return (5_500 + 15 * ((n - 1_000_001) / 20_000) + 5) / 10;
    }

    function costOf(uint256 shares) public view returns (uint256 cost) {
        uint256 n = totalMinted;
        for (uint256 i; i < shares; i++) {
            cost += priceUnits(n + 1 + i) * basePrice / 100;
        }
    }

    function quotaOf(uint256 id) public view returns (uint256) {
        return BASE_PER_ID + extraQuota[id];
    }

    function opened() public view returns (bool) {
        return openedTime != 0;
    }

    function reserves() public view returns (uint256 rBnb, uint256 rToken) {
        (uint112 r0, uint112 r1,) = pair.getReserves();
        (rBnb, rToken) = _bnbIs0 ? (uint256(r0), uint256(r1)) : (uint256(r1), uint256(r0));
    }

    function circulating() public view returns (uint256) {
        return token.totalSupply() - token.balanceOf(address(pair)) - token.balanceOf(DEAD)
            - token.balanceOf(address(this));
    }

    function floorValue() public view returns (uint256) {
        return totalPaid * FLOOR_BPS / 10_000;
    }

    /// @notice 等级：0 普通 / 1 白银 / 2 黄金
    function levelOf(address who) public view returns (uint256) {
        uint256 n = validInvites[who];
        if (n >= GOLD_AT) return 2;
        if (n >= SILVER_AT) return 1;
        return 0;
    }

    /// @notice 推荐人当前返利比例（万分比）；无效推荐人返回 0
    function rebateBpsOf(address who) public view returns (uint256) {
        if (who == address(0)) return 0;
        uint256 level = levelOf(who);
        if (level == 2) return REF_BPS_GOLD;
        if (level == 1) return REF_BPS_SILVER;
        return REF_BPS_BASE;
    }

    // ---------------------------------------------------------------------
    // 管理
    // ---------------------------------------------------------------------

    function _onlyAdmin() private view {
        if (msg.sender != admin) revert NotAdmin();
        if (renounced) revert AdminRenounced();
    }

    function setPaused(bool next) external {
        _onlyAdmin();
        paused = next;
        emit PausedSet(next);
    }

    function openEarly() external nonReentrant {
        _onlyAdmin();
        if (opened() || totalMinted == 0 || totalMinted >= openAt) revert CannotOpenEarly();
        uint256 bnbIn = pendingBnb;
        uint256 tokensIn = bnbIn * openTokens / openBnb;
        if (bnbIn == 0 || tokensIn != pendingTokens) revert BadPayment();
        _open(bnbIn, tokensIn);
        emit EarlyOpened(totalMinted);
    }

    function setPoolBlocked(address pool, bool blocked) external {
        _onlyAdmin();
        if (
            pool == address(pair) || pool == address(this) || pool == marketing
                || pool == admin || pool == address(token) || pool == DEAD || unblockable[pool]
                || pool.code.length == 0 || _is7702(pool)
        ) revert NotBlockable();
        token.setPoolBlocked(pool, blocked);
        emit PoolBlocked(pool, blocked);
    }

    function renounce() external {
        _onlyAdmin();
        renounced = true;
        paused = false;
        token.disableBlocks();
        emit Renounced();
    }

    function _is7702(address a) private view returns (bool) {
        if (a.code.length != 23) return false;
        bytes memory code = a.code;
        return code[0] == 0xef && code[1] == 0x01 && code[2] == 0x00;
    }

    // ---------------------------------------------------------------------
    // Agent ID / 推荐
    // ---------------------------------------------------------------------

    function _agent(address from) internal view returns (uint256 id, bool ok) {
        try registrar.handleOf(from) returns (string memory handle) {
            if (bytes(handle).length == 0) return (0, false);
            id = uint256(keccak256(bytes(handle)));
            try registrar.ownerOf(id) returns (address owner) {
                ok = owner == from;
            } catch {
                ok = false;
            }
        } catch {
            ok = false;
        }
    }

    // ---------------------------------------------------------------------
    // 铸造
    // ---------------------------------------------------------------------

    function mint(
        uint256 shares,
        address referrer,
        uint256 maxCost,
        uint256 expectedStart,
        uint256 minTokens,
        uint256 deadline
    ) external payable nonReentrant {
        _mintWithBnb(shares, referrer, maxCost, expectedStart, minTokens, deadline);
    }

    function mintWithBnb(
        uint256 shares,
        address referrer,
        uint256 maxCost,
        uint256 expectedStart,
        uint256 minTokens,
        uint256 deadline
    ) external payable nonReentrant {
        _mintWithBnb(shares, referrer, maxCost, expectedStart, minTokens, deadline);
    }

    function _mintWithBnb(
        uint256 shares,
        address referrer,
        uint256 maxCost,
        uint256 expectedStart,
        uint256 minTokens,
        uint256 deadline
    ) private {
        uint256 id = _check(shares, expectedStart, deadline);
        uint256 cost = costOf(shares);
        if (cost > maxCost) revert OverMaxCost();
        if (msg.value < cost) revert BadPayment();

        _mintShares(id, shares, cost, referrer, minTokens);

        uint256 refund = msg.value - cost;
        if (refund > 0) {
            (bool ok,) = msg.sender.call{value: refund}("");
            if (!ok) revert RefundFailed();
        }
    }

    function _check(uint256 shares, uint256 expectedStart, uint256 deadline) private view returns (uint256 id) {
        if (paused) revert Paused();
        if (block.timestamp > deadline) revert Expired();
        if (shares == 0 || shares > MAX_PER_TX) revert BadShares();
        if (totalMinted + shares > TOTAL_SHARES) revert SoldOut();
        if (totalMinted + 1 != expectedStart) revert BadStart();
        bool ok;
        (id, ok) = _agent(msg.sender);
        if (!ok) revert NoAgent();
        if (mintedCount[id] + shares > quotaOf(id)) revert Quota();
    }

    struct Pool {
        uint256 u;
        uint256 t;
        uint256 wU;
        uint256 wT;
        uint256 circ;
        uint256 supply;
        uint256 addU;
        uint256 addT;
        uint256 burnT;
        uint256 userT;
    }

    function _mintShares(uint256 id, uint256 shares, uint256 cost, address referrer, uint256 minTokens) private {
        mintedCount[id] += shares;

        // 首次付费 mint 时绑定推荐人；推荐人必须已 mint 过且持有有效 Agent ID
        if (!paidOnce[msg.sender]) {
            paidOnce[msg.sender] = true;
            if (referrer != address(0) && referrer != msg.sender && paidOnce[referrer]) {
                (uint256 rid, bool ok) = _agent(referrer);
                if (ok) {
                    referrerOf[msg.sender] = referrer;
                    referrerIdOf[msg.sender] = rid;
                    emit ReferralBound(msg.sender, referrer, rid);
                }
            }
        }

        address ref = referrerOf[msg.sender];
        uint256 refBps = ref == address(0) ? 0 : rebateBpsOf(ref);

        bool live = opened();
        uint256 first = totalMinted + 1;
        uint256 refTotal;
        uint256 mktTotal;
        uint256 poolTotal;
        uint256 userTotal;
        Pool memory p;
        if (live) _loadPool(p);

        for (uint256 n = first; n < first + shares; n++) {
            uint256 pay = priceUnits(n) * basePrice / 100;
            uint256 refCut = pay * refBps / 10_000;
            uint256 mktCut = pay * (REWARD_BPS - refBps) / 10_000;
            uint256 poolCut = pay - refCut - mktCut;
            refTotal += refCut;
            mktTotal += mktCut;
            poolTotal += poolCut;
            totalPaid += pay;

            // 80% 先换成 WBNB：开池前累积、开池后直接加池
            IWrappedBNB(wbnb).deposit{value: poolCut}();

            if (!live) {
                p.userT += USER_SHARE;
                pendingBnb += poolCut;
                pendingTokens += POOL_SHARE;
                token.mint(address(this), POOL_SHARE);
                if (n == openAt) {
                    token.mint(msg.sender, p.userT);
                    userTotal += p.userT;
                    p.userT = 0;
                    if (pendingBnb != openBnb || pendingTokens != openTokens) revert BadPayment();
                    _open(openBnb, openTokens);
                    live = true;
                    _loadPool(p);
                }
            } else {
                _curveShare(p, n, poolCut);
            }
        }
        totalMinted = first + shares - 1;

        if (p.userT > 0) {
            token.mint(msg.sender, p.userT);
            userTotal += p.userT;
        }
        if (userTotal < minTokens) revert MinTokens();
        if (live && p.addU > 0) _settle(p);

        // 20% 分账：有效推荐人拿 refBps，营销拿剩余；无效推荐时营销拿满 20%
        _payOrOwe(ref, refTotal);
        _payOrOwe(marketing, mktTotal);

        // 邀请：每个被邀请人单独计算，每 2 份 +1 额度（不跨朋友合并）；
        // 终生累计 10 份计 1 个有效邀请（只计一次）
        if (ref != address(0)) {
            uint256 rid = referrerIdOf[msg.sender];
            uint256 newShares = inviteShares[msg.sender] + shares;
            inviteShares[msg.sender] = newShares;

            uint256 newPairs = newShares / 2;
            uint256 prevPairs = quotaCredited[msg.sender];
            if (newPairs > prevPairs) {
                extraQuota[rid] += newPairs - prevPairs;
                quotaCredited[msg.sender] = newPairs;
                emit InviteQuota(ref, msg.sender, newPairs - prevPairs, quotaOf(rid));
            }

            if (!inviteCounted[msg.sender] && newShares >= SILVER_AT) {
                inviteCounted[msg.sender] = true;
                uint256 n = ++validInvites[ref];
                if (n == SILVER_AT || n == GOLD_AT) {
                    emit LevelUp(ref, n == GOLD_AT ? 2 : 1, n);
                }
            }
        }

        emit Minted(msg.sender, id, first, shares, cost, ref, refTotal, mktTotal);

        // 本笔发生了燃烧就跳过自动税币兑换：兑换是一次卖出，会把刚托起来的价格又压下去
        if (live && p.burnT == 0 && lastTaxSwapBlock != block.number && token.balanceOf(address(this)) > 0) {
            try this.swapTaxSelf() {}
            catch (bytes memory why) {
                emit TaxSwapFailed(why);
            }
        }
    }

    function _loadPool(Pool memory p) private {
        (p.u, p.t) = reserves();
        // 窗口过期：用本笔交易开始时的储备重开
        // forge-lint: disable-next-line(block-timestamp)
        if (block.timestamp >= uint256(riseWindowStart) + RISE_WINDOW) _resetWindow(p.u, p.t);
        p.wU = riseWindowU;
        p.wT = riseWindowT;
        p.circ = circulating();
        p.supply = token.totalSupply();
    }

    /// @dev 重开限速窗口：起点价不超过上一窗口上限价，防“先拉价再开窗”
    function _resetWindow(uint256 u, uint256 t) private {
        uint256 prevT = riseWindowT;
        if (prevT != 0) {
            uint256 capNum = uint256(riseWindowU) * (10_000 + RISE_CAP_BPS);
            if (u * prevT * 10_000 > t * capNum) u = capNum * t / (prevT * 10_000);
        }
        // forge-lint: disable-next-line(unsafe-typecast)
        riseWindowStart = uint40(block.timestamp);
        // forge-lint: disable-next-line(unsafe-typecast)
        riseWindowU = uint104(u);
        // forge-lint: disable-next-line(unsafe-typecast)
        riseWindowT = uint112(t);
        emit RiseWindowReset(block.timestamp, u, t);
    }

    function _curveShare(Pool memory p, uint256 n, uint256 lpBnb) private {
        uint256 pay = priceUnits(n) * basePrice / 100;
        uint256 userT = n <= openAt ? USER_SHARE : pay * p.t * 10_000 / (p.u * MINT_PRICE_BPS);
        uint256 lpT = (lpBnb * p.t + p.u - 1) / p.u;
        p.supply += userT + lpT;
        if (p.supply > MAX_SUPPLY) revert SoldOut();
        p.userT += userT;
        p.circ += userT;
        p.u += lpBnb;
        p.t += lpT;
        p.addU += lpBnb;
        p.addT += lpT;

        // 烧池：next = max(目标, 预算, 限速, 保底)，next >= p.t 时不烧
        uint256 next = BurnMath.nextPoolTokens(
            p.u,
            p.t,
            p.circ,
            totalPaid * FLOOR_BPS / 10_000,
            pay,
            p.wU,
            p.wT,
            BURN_BUDGET_BPS,
            RISE_CAP_BPS,
            POOL_FLOOR_BPS
        );
        if (next >= p.t) return;
        uint256 burn = p.t - next;
        p.t = next;
        p.burnT += burn;
        emit PoolBurned(n, burn);
    }

    function _settle(Pool memory p) private {
        IERC20(wbnb).safeTransfer(address(pair), p.addU);
        token.mint(address(pair), p.addT);
        pair.mint(DEAD);
        if (p.burnT > 0) {
            token.burnFromPair(p.burnT);
        }
        pair.sync();
    }

    function _open(uint256 bnbIn, uint256 tokensIn) private {
        pendingBnb = 0;
        pendingTokens = 0;
        IERC20(wbnb).safeTransfer(address(pair), bnbIn);
        IERC20(address(token)).safeTransfer(address(pair), tokensIn);
        uint256 lp = pair.mint(DEAD);
        token.enableTrading();
        pair.sync();
        openedTime = block.timestamp;
        (uint256 u, uint256 t) = reserves();
        _resetWindow(u, t);
        emit Opened(bnbIn, tokensIn, lp);
    }

    // ---------------------------------------------------------------------
    // 税币兑换
    // ---------------------------------------------------------------------

    function _swapOn(IPancakePair lp, address tokenIn, address to) private {
        (uint112 r0, uint112 r1,) = lp.getReserves();
        bool inIs0 = lp.token0() == tokenIn;
        (uint256 rIn, uint256 rOut) = inIs0 ? (uint256(r0), uint256(r1)) : (uint256(r1), uint256(r0));
        uint256 actualIn = IERC20(tokenIn).balanceOf(address(lp)) - rIn;
        uint256 out = PancakeMath.amountOut(actualIn, rIn, rOut, swapFeeBps);
        (uint256 out0, uint256 out1) = inIs0 ? (uint256(0), out) : (out, uint256(0));
        lp.swap(out0, out1, to, "");
    }

    function swapTax() external nonReentrant {
        if (!opened()) revert NotOpen();
        if (lastTaxSwapBlock == block.number) revert SwappedThisBlock();
        _swapTax();
    }

    function swapTaxSelf() external {
        if (msg.sender != address(this)) revert OnlySelf();
        _swapTax();
    }

    function _swapTax() private {
        (, uint256 rToken) = reserves();
        uint256 amount = token.balanceOf(address(this));
        uint256 cap = rToken * TAX_SWAP_BPS / 10_000;
        if (amount > cap) amount = cap;
        if (amount == 0) revert NothingToSwap();
        lastTaxSwapBlock = block.number;
        IERC20(address(token)).safeTransfer(address(pair), amount);
        uint256 before = IERC20(wbnb).balanceOf(address(this));
        _swapOn(pair, address(token), address(this));
        uint256 bnbOut = IERC20(wbnb).balanceOf(address(this)) - before;
        IWrappedBNB(wbnb).withdraw(bnbOut);
        _payOrOwe(marketing, bnbOut);
        emit TaxSwapped(amount, bnbOut);
    }

    // ---------------------------------------------------------------------
    // 付款与欠款
    // ---------------------------------------------------------------------

    function _payOrOwe(address to, uint256 amount) private {
        if (amount == 0) return;
        (bool ok,) = to.call{value: amount, gas: REBATE_GAS}("");
        if (!ok) {
            owedOf[to] += amount;
            totalOwed += amount;
            emit PayoutOwed(to, amount);
        }
    }

    function claimOwed() external nonReentrant {
        uint256 amount = owedOf[msg.sender];
        if (amount == 0) revert NothingOwed();
        owedOf[msg.sender] = 0;
        totalOwed -= amount;
        (bool ok,) = msg.sender.call{value: amount}("");
        if (!ok) revert PayoutFailed();
        emit OwedClaimed(msg.sender, amount);
    }
}
