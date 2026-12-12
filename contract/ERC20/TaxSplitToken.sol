// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/// @dev DEX 工厂接口（Uniswap V2 分叉）
interface IDexV2Factory {
    /// @notice 创建 tokenA/tokenB 交易对；已存在则直接返回现有地址
    function createPair(address tokenA, address tokenB) external returns (address pair);
    /// @notice 查询两个代币对应的交易对地址
    function getPair(address tokenA, address tokenB) external view returns (address pair);
}

/// @dev DEX 交易对接口；pair 本身即 LP 代币，balanceOf/totalSupply 用于实时分红
interface IDexV2Pair {
    /// @notice 排序后较小的代币地址
    function token0() external view returns (address);
    /// @notice 排序后较大的代币地址
    function token1() external view returns (address);
    /// @notice 读取当前储备与最近更新时间
    function getReserves()
        external
        view
        returns (uint112 reserve0, uint112 reserve1, uint32 blockTimestampLast);
    /// @notice 把储备强制同步为当前实际余额（底池燃烧后必须调用）
    function sync() external;
    /// @notice LP 代币余额（pair 自身就是 LP ERC20）
    function balanceOf(address account) external view returns (uint256);
    /// @notice LP 代币总供应，分红按 余额/总供应 实时计算
    function totalSupply() external view returns (uint256);
}

/// @dev DEX Router02 接口：兑换 + 双边加池（双边加池模式）
interface IDexV2Router02 {
    /// @notice 路由对应的工厂地址
    function factory() external view returns (address);

    /// @notice 精确输入兑换，兼容转账扣税代币（按实际到账量计算输出）
    function swapExactTokensForTokensSupportingFeeOnTransferTokens(
        uint256 amountIn,
        uint256 amountOutMin,
        address[] calldata path,
        address to,
        uint256 deadline
    ) external;

    /// @notice 双边添加流动性，按储备比例最优配对，LP 铸给 to
    function addLiquidity(
        address tokenA,
        address tokenB,
        uint256 amountADesired,
        uint256 amountBDesired,
        uint256 amountAMin,
        uint256 amountBMin,
        address to,
        uint256 deadline
    ) external returns (uint256 amountA, uint256 amountB, uint256 liquidity);
}

/**
 * 买卖税 / LP 分红 / 动态卖税 / 盈利税 / 撤池税 / 底池通缩代币
 *
 * 机制总览（以最新需求为准）：
 * 1. 基础买卖税 5%（买/卖默认均 5%），按固定比例拆分：
 *      20% 直接打入黑洞销毁
 *      10% 营销钱包（换 USDT 后发放）
 *       5% 回流底池（双边加池，见下）
 *      65% LP 分红（换 USDT 后按实时 LP 份额直推持有者）
 *    其中 10%+65%=75% 的税费代币累积后由 processTax 换成 USDT 再分配。
 * 2. 动态卖税：每个 UTC 日（北京时间 8 点起）keeper 可调用一次 snapshotPrice，
 *    相对上一次快照价计算跌幅，按线性插值上调卖税：
 *      跌 <5%        → 5%
 *      跌 5%~8%      → 8%~13%
 *      跌 8%~15%     → 13%~20%
 *      跌 15%~25%    → 20%~30%
 *      跌 >=25%      → 30% 封顶
 *    卖税中超出基础 5% 的部分，代币直接转营销钱包。
 * 3. 盈利税 30%：合约记录每地址买入加权均价作成本，卖出时以当前现货价判断，
 *    仅对“现货价高于成本”的盈利部分征 30%，代币并入回流桶双边回流。在卖税之外叠加。
 * 4. 撤池税：按全局底池创建时间阶梯（所有地址同一时钟）：
 *      <180 天 80%，180~365 天 50%，>=365 天 0%。
 *    扣除部分代币全部直接转营销钱包（不销毁）。
 *    注意：只能拦截代币一侧，USDT 一侧无法在代币层收税。
 * 5. 底池通缩：任何人可调用 burnPairDaily，默认每满 1 天按 pairBurnBps（默认 1%）
 *    把底池代币余额转入黑洞并 sync；周期与比例可由 owner 调整。
 * 6. 双边回流（双边加池模式）：回流桶代币留一半，另一半换 USDT，
 *    再 addLiquidity(代币, USDT) 等比加池，LP 铸给营销钱包。不压价。
 * 7. LP 分红（实时直推模式）：交易自动登记 lpProviders；普通买卖与钱包转账末尾
 *    以 gas 上限轮询 _processLP（免费名单、铸造、销毁不触发），约每 lpRewardInterval 块
 *    按 实时 LP 余额/总供应 把分红 USDT 直推持有者钱包。`pendingOf` 仅为估算，
 *    实际分红由 _processLP 直推，无需 claim，也无快照延迟。
 *
 * 关键设计：
 * - 撤池识别：代币从 pair 转出且 pair 的 USDT 余额 <= 储备 ⇒ 撤池。
 * - K 值安全：所有税费子转账之和严格等于原转账量；基础税中的黑洞销毁在转账内完成，
 *   回流换 U/加池只在独立函数中于 swap 之外执行；双边加池走 router.addLiquidity
 *   由 pair.mint 更新储备。
 * - 加池（代币转入 pair）按卖出处理，会收卖税+盈利税；owner 默认免手续费，
 *   主 LP 由 owner 添加不受影响。如需免除其他地址，用 setExcludedFromFees。
 */
contract TaxSplitToken is ERC20, Ownable2Step, ReentrancyGuard {
    using SafeERC20 for IERC20;

    uint256 public constant BPS = 10_000;
    uint256 public constant MAX_BUY_SELL_TAX_BPS = 1_500; // 基础买卖税上限 15%
    uint256 public constant MAX_WITHDRAW_BPS = 9_000; // 撤池税最高 90%
    uint256 public constant MAX_PAIR_BURN_BPS = 500; // 单次最多烧底池 5%
    uint256 public constant MIN_PAIR_BURN_INTERVAL = 6 hours;
    uint256 public constant LP_PROCESS_GAS = 500_000; // _processLP 单次 gas 上限

    // ---- 基础税固定拆分（占基础 5% 税的比例，合计 100%）----
    uint256 public constant BASE_TAX_BPS = 500; // 基础税 5%，动态卖税的拆分基准
    uint256 public constant BURN_SHARE_BPS = 2_000; // 20% 烧黑洞
    uint256 public constant MARKETING_SHARE_BPS = 1_000; // 10% 营销（USDT）
    uint256 public constant POOL_RETURN_SHARE_BPS = 500; // 5% 回流底池（双边）
    uint256 public constant LP_DIVIDEND_SHARE_BPS = 6_500; // 65% LP 分红（USDT）
    uint256 public constant PROFIT_TAX_BPS = 3_000; // 盈利税 30%
    uint256 public constant MAX_DYNAMIC_SELL_BPS = 3_000; // 动态卖税封顶 30%

    address public constant DEAD = 0x000000000000000000000000000000000000dEaD;

    IERC20 public immutable usdt;
    IDexV2Router02 public immutable router;
    address public immutable pair;
    uint256 public immutable poolCreatedAt;

    address public marketingWallet;
    address public keeper;
    bool public tradingEnabled;

    // ---- 基础买卖税（可配置，默认 5%）----
    uint256 public buyTaxBps = 500;
    uint256 public sellTaxBps = 500;

    // ---- 动态卖税（每日快照更新）----
    uint256 public lastSnapshotPrice; // 上次快照价（USDT wei / 1e18 代币）
    uint256 public lastSnapshotDay; // 上次快照的 UTC 天序号
    uint256 public currentDropBps; // 相对上次快照的跌幅（基点）
    uint256 public dynamicSellTaxBps = 500; // 当前生效的动态卖税

    // ---- 撤池税阶梯（全局底池时钟）----
    uint256 public withdrawPhase1End = 180 days; // 满 6 个月降档
    uint256 public withdrawPhase2End = 365 days;
    uint256 public withdrawPhase1Bps = 8_000; // 80%
    uint256 public withdrawPhase2Bps = 5_000; // 50%

    // ---- 底池每日通缩 ----
    uint256 public pairBurnBps = 100; // 1%
    uint256 public pairBurnInterval = 1 days;
    uint256 public lastPairBurnAt;

    // ---- 盈利税成本基准 ----
    /// @notice 每地址买入加权均价（USDT wei / 1e18 代币），0 表示无成本记录
    mapping(address => uint256) public avgCostUsdt;

    // ---- 合约内代币分桶 ----
    uint256 public swapTaxTokens; // 待换 USDT 的税费（营销+LP分红部分）
    uint256 public poolReturnTokens; // 待双边回流的代币（5%回流+盈利税）

    // ---- LP 分红（实时直推模式：列表 + gas 轮询直推）----
    address[] private lpProviders; // 交易自动登记的候选分红地址
    mapping(address => uint256) private lpProviderIndex; // 下标+1，0 表示未登记
    mapping(address => bool) public excludeLpProvider; // 排除分红名单
    uint256 private currentIndex; // 轮询游标
    uint256 public lpRewardCondition = 1e18; // 触发分红的最小 USDT 准备金
    uint256 public lpRewardInterval = 200; // 分红最小间隔（块），约 10 分钟
    uint256 private progressLPBlock; // 上次执行分红的块号
    uint256 public lpDividendReserve; // USDT 分红准备金（processTax 注入）
    uint256 public totalLpDividendsDistributed; // 累计已发放 USDT
    bool private _processingLP; // _processLP 防重入

    // ---- 税费处理 ----
    uint256 public swapThreshold;
    uint256 public maxSwapPerCall;
    bool private _inSwap;

    mapping(address => bool) public isAmmPair;
    mapping(address => bool) public isExcludedFromFees;

    event TradingEnabled(bool enabled);
    event TaxesUpdated(uint256 buyBps, uint256 sellBps);
    event PriceSnapshotted(uint256 price, uint256 dropBps, uint256 sellTaxBps);
    event WithdrawScheduleUpdated(
        uint256 phase1End,
        uint256 phase2End,
        uint256 phase1Bps,
        uint256 phase2Bps
    );
    event PairBurnUpdated(uint256 bps, uint256 interval);
    event PairBurned(uint256 amount, uint256 remaining, uint256 timestamp);
    event PoolReturned(uint256 tokenAmount, uint256 usdtAmount, uint256 liquidity);
    event WithdrawalTaxed(address indexed lp, uint256 amount, uint256 taxAmount, uint256 taxBps);
    event ProfitTaxed(address indexed seller, uint256 amount, uint256 profitTax);
    event TaxProcessed(uint256 tokenAmount, uint256 usdtReceived, uint256 marketingAmount, uint256 dividendAmount);
    event TaxSwapFailed(uint256 tokenAmount);
    event DividendPaid(address indexed account, uint256 amount, bool automatic);
    event LpDividendProcessed(uint256 processed, uint256 paid, uint256 remaining);
    event LpProviderAdded(address indexed account);
    event ExcludeLpProviderUpdated(address indexed account, bool excluded);
    event LpRewardConditionUpdated(uint256 amount);
    event LpRewardIntervalUpdated(uint256 blocks);
    event FeeExclusionUpdated(address indexed account, bool excluded);
    event AmmPairUpdated(address indexed pair, bool enabled);
    event KeeperUpdated(address indexed keeper);
    event MarketingWalletUpdated(address indexed wallet);
    event SwapLimitsUpdated(uint256 threshold, uint256 maxPerCall);
    event Rescued(address indexed token, address indexed to, uint256 amount);

    /// @dev 仅 keeper 或 owner；keeper 负责每日快照/换税/回流等运维
    modifier onlyKeeper() {
        require(msg.sender == keeper || msg.sender == owner(), "Not keeper");
        _;
    }

    /// @notice 部署代币并自动创建 代币/USDT 交易对；撤池税计时从此刻开始
    /// @param name_ 代币名称
    /// @param symbol_ 代币符号
    /// @param initialOwner_ 初始 owner（两步转移），同时担任初始 keeper
    /// @param router_ DEX Router02 地址
    /// @param usdt_ 计价币/分红币 USDT 地址
    /// @param marketing_ 营销钱包（同时接收双边回流铸出的 LP）
    /// @param initialSupply_ 初始铸造总量（含精度）
    /// @param supplyReceiver_ 初始代币接收地址
    constructor(
        string memory name_,
        string memory symbol_,
        address initialOwner_,
        address router_,
        address usdt_,
        address marketing_,
        uint256 initialSupply_,
        address supplyReceiver_
    ) ERC20(name_, symbol_) Ownable(initialOwner_) {
        require(router_ != address(0), "Router=0");
        require(usdt_ != address(0) && usdt_ != address(this), "Quote=0");
        require(marketing_ != address(0), "Marketing=0");
        require(initialSupply_ > 0, "Supply=0");
        require(supplyReceiver_ != address(0), "Receiver=0");

        router = IDexV2Router02(router_);
        usdt = IERC20(usdt_);
        marketingWallet = marketing_;
        keeper = initialOwner_;

        address pair_ = IDexV2Factory(router.factory()).createPair(address(this), usdt_);
        require(pair_ != address(0), "Pair=0");
        pair = pair_;
        isAmmPair[pair_] = true;

        poolCreatedAt = block.timestamp;
        lastPairBurnAt = block.timestamp;
        lastSnapshotDay = block.timestamp / 1 days;

        // 免手续费：owner/合约/营销/黑洞/路由；pair 必须交税
        isExcludedFromFees[initialOwner_] = true;
        isExcludedFromFees[address(this)] = true;
        isExcludedFromFees[marketing_] = true;
        isExcludedFromFees[DEAD] = true;
        isExcludedFromFees[router_] = true;

        // LP 分红排除：零地址/黑洞/pair（pair 不应持有 LP）
        excludeLpProvider[address(0)] = true;
        excludeLpProvider[DEAD] = true;
        excludeLpProvider[pair_] = true;

        swapThreshold = initialSupply_ / 1_000;
        if (swapThreshold == 0) swapThreshold = 1;
        maxSwapPerCall = initialSupply_ / 200;
        if (maxSwapPerCall == 0) maxSwapPerCall = 1;

        try IERC20Metadata(usdt_).decimals() returns (uint8 d) {
            lpRewardCondition = d <= 18 ? 10 ** uint256(d) : 1e18;
        } catch {
            lpRewardCondition = 1e18;
        }

        _approve(address(this), router_, type(uint256).max);
        usdt.forceApprove(router_, type(uint256).max);

        _mint(supplyReceiver_, initialSupply_);
    }

    // ---------------------------------------------------------------------
    // Views
    // ---------------------------------------------------------------------

    /// @notice 当前撤池税率（按全局底池创建时间计算）
    /// @return 撤池税率，基点（10000 = 100%）
    function currentWithdrawTaxBps() public view returns (uint256) {
        uint256 age = block.timestamp - poolCreatedAt;
        if (age < withdrawPhase1End) return withdrawPhase1Bps;
        if (age < withdrawPhase2End) return withdrawPhase2Bps;
        return 0;
    }

    /// @notice 当前生效卖税 = max(基础卖税, 动态卖税)
    function effectiveSellTaxBps() public view returns (uint256) {
        return dynamicSellTaxBps > sellTaxBps ? dynamicSellTaxBps : sellTaxBps;
    }

    /// @notice 底池现货价（USDT wei / 1e18 代币），取储备比
    function spotPrice() public view returns (uint256) {
        (, uint256 quoteReserve, uint256 tokenReserve) = _quoteInfo();
        if (tokenReserve == 0) return 0;
        return (quoteReserve * 1e18) / tokenReserve;
    }

    /// @notice 已登记的分红候选地址数量
    function lpProvidersLength() external view returns (uint256) {
        return lpProviders.length;
    }

    /// @notice 按下标读取分红候选地址
    function lpProviderAt(uint256 i) external view returns (address) {
        return lpProviders[i];
    }

    /// @notice 某地址当前可分得的 USDT 估算（实时 LP 余额/总供应 × 准备金）
    function pendingOf(address account) external view returns (uint256) {
        if (excludeLpProvider[account]) return 0;
        uint256 totalPair = IDexV2Pair(pair).totalSupply();
        if (totalPair == 0) return 0;
        uint256 bal = IDexV2Pair(pair).balanceOf(account);
        return (lpDividendReserve * bal) / totalPair;
    }

    // ---------------------------------------------------------------------
    // ERC20 钩子：税费 / 撤池识别 / 盈利税 / 成本基准 / LP 分红
    // ---------------------------------------------------------------------

    /// @dev 所有转账统一入口（OZ v5 钩子）：
    /// 1) 铸造/销毁直接放行；2) 换税中/免费名单免税放行；
    /// 3) pair 转出区分买入/撤池并登记买方；转入 pair 按卖出并登记卖方；
    /// 4) 普通转账免税并结转成本基准；5) 普通转账末尾轮询 _processLP 直推分红。
    function _update(address from, address to, uint256 value) internal override {
        if (value == 0) {
            super._update(from, to, value);
            return;
        }
        if (from == address(0) || to == address(0)) {
            super._update(from, to, value);
            return;
        }
        if (_inSwap || isExcludedFromFees[from] || isExcludedFromFees[to]) {
            _move(from, to, value);
            return;
        }

        bool fromPair = isAmmPair[from];
        bool toPair = isAmmPair[to];
        if (fromPair || toPair) require(tradingEnabled, "Trading not enabled");

        if (fromPair) {
            _addLpProvider(to);
            if (_isLiquidityRemoval(from)) {
                uint256 tax = (value * currentWithdrawTaxBps()) / BPS;
                _recordAcquire(to, value - tax, spotPrice()); // 撤池取回按现货记成本
                _takeWithdrawTax(from, to, value);
            } else {
                uint256 tax = (value * buyTaxBps) / BPS;
                _recordAcquire(to, value - tax, _buyExecutionPrice(value - tax)); // 按实际到手数量记加权成本
                _takeBuyTax(from, to, value);
            }
        } else if (toPair) {
            _addLpProvider(from);
            _takeSellTax(from, to, value);
        } else {
            _move(from, to, value);
            _carryBasis(to, from, value); // 钱包间转账结转成本，防止洗成本
        }

        _processLP(LP_PROCESS_GAS); // 交易末尾轮询直推 LP 分红
    }

    /// @dev 买入税（默认5%，可配置）：按 20%烧/5%回流/75%换USDT 拆分，子转账之和=value
    function _takeBuyTax(address from, address to, uint256 value) private {
        uint256 tax = (value * buyTaxBps) / BPS;
        _splitBaseTax(from, tax);
        _move(from, to, value - tax);
    }

    /// @dev 卖出税：基础税（默认5%，可配置）拆分 + 超出基础部分直转营销 + 盈利税30%回流，之和=value
    function _takeSellTax(address from, address to, uint256 value) private {
        uint256 effBps = effectiveSellTaxBps();
        uint256 baseBps = effBps > BASE_TAX_BPS ? BASE_TAX_BPS : effBps;
        uint256 baseTax = (value * baseBps) / BPS;
        uint256 extraTax = (value * (effBps - baseBps)) / BPS;

        _splitBaseTax(from, baseTax);
        if (extraTax > 0) _move(from, marketingWallet, extraTax); // 超出部分直转营销

        uint256 profitTax = _profitTax(from, value);
        if (profitTax > 0) {
            poolReturnTokens += profitTax;
            _move(from, address(this), profitTax);
            emit ProfitTaxed(from, value, profitTax);
        }

        _move(from, to, value - baseTax - extraTax - profitTax);
    }

    /// @dev 基础税拆分：20%烧黑洞、5%回流桶、75%换USDT桶（营销10+LP分红65）
    function _splitBaseTax(address from, uint256 tax) private {
        if (tax == 0) return;
        uint256 burn = (tax * BURN_SHARE_BPS) / BPS;
        uint256 pool = (tax * POOL_RETURN_SHARE_BPS) / BPS;
        uint256 swapPart = tax - burn - pool;
        if (burn > 0) _move(from, DEAD, burn);
        if (pool > 0) {
            poolReturnTokens += pool;
            _move(from, address(this), pool);
        }
        if (swapPart > 0) {
            swapTaxTokens += swapPart;
            _move(from, address(this), swapPart);
        }
    }

    /// @dev 撤池税：按阶梯税率全额直转营销钱包（代币），不销毁
    function _takeWithdrawTax(address from, address to, uint256 value) private {
        uint256 taxBps_ = currentWithdrawTaxBps();
        uint256 tax = (value * taxBps_) / BPS;
        if (tax > 0) _move(from, marketingWallet, tax);
        _move(from, to, value - tax);
        emit WithdrawalTaxed(to, value, tax, taxBps_);
    }

    /// @dev 盈利税：spot>avg 时对盈利部分征 30%。avg=0（无成本记录）不征。
    /// 盈利比例 = (spot-avg)/spot，税代币 = value * 盈利比例 * 30%。
    function _profitTax(address seller, uint256 value) private view returns (uint256) {
        uint256 spot = spotPrice();
        uint256 avg = avgCostUsdt[seller];
        if (avg == 0 || spot <= avg) return 0;
        return (value * (spot - avg) * PROFIT_TAX_BPS) / (spot * BPS);
    }

    /// @dev 买入/撤池取回时更新加权均价成本（必须在余额变动前调用）
    function _recordAcquire(address to, uint256 net, uint256 price) private {
        if (net == 0 || price == 0) return;
        uint256 oldBal = balanceOf(to);
        uint256 oldAvg = avgCostUsdt[to];
        avgCostUsdt[to] = (oldAvg * oldBal + price * net) / (oldBal + net);
    }

    /// @dev 钱包间转账把发送方均价结转给接收方（余额变动后调用）
    function _carryBasis(address to, address from, uint256 value) private {
        uint256 newBal = balanceOf(to);
        uint256 oldBal = newBal - value;
        uint256 senderAvg = avgCostUsdt[from];
        avgCostUsdt[to] = (avgCostUsdt[to] * oldBal + senderAvg * value) / newBal;
    }

    /// @dev 买入实际成交价 = 本次打入 pair 的 USDT / 买方实际到手代币量（含滑点与买入税）
    function _buyExecutionPrice(uint256 netValue) private view returns (uint256) {
        (address quote, uint256 quoteReserve, ) = _quoteInfo();
        uint256 quoteIn = IERC20(quote).balanceOf(pair) - quoteReserve;
        return (quoteIn * 1e18) / netValue;
    }

    /// @dev 读取主交易对的计价币/储备（按 token0 排序自适应）
    function _quoteInfo()
        private
        view
        returns (address quote, uint256 quoteReserve, uint256 tokenReserve)
    {
        IDexV2Pair p = IDexV2Pair(pair);
        address t0 = p.token0();
        (uint112 r0, uint112 r1, ) = p.getReserves();
        if (t0 == address(this)) {
            quote = p.token1();
            quoteReserve = r1;
            tokenReserve = r0;
        } else {
            quote = t0;
            quoteReserve = r0;
            tokenReserve = r1;
        }
    }

    /// @dev 撤池识别：pair 的 USDT 余额 <= 储备 ⇒ 撤池（买入时必然 > 储备）。
    /// 与 token0/token1 排序无关；skim 也按撤池收税。
    function _isLiquidityRemoval(address ammPair) private view returns (bool) {
        IDexV2Pair p = IDexV2Pair(ammPair);
        address t0 = p.token0();
        address t1 = p.token1();
        require(t0 == address(this) || t1 == address(this), "Not token pair");
        (uint112 r0, uint112 r1, ) = p.getReserves();
        address quote = t0 == address(this) ? t1 : t0;
        uint256 quoteReserve = t0 == address(this) ? r1 : r0;
        return IERC20(quote).balanceOf(ammPair) <= quoteReserve;
    }

    /// @dev 内部转账：直接走底层余额转移，不重复触发钩子/收税
    function _move(address from, address to, uint256 value) private {
        if (value == 0) return;
        super._update(from, to, value);
    }

    // ---------------------------------------------------------------------
    // LP 分红（实时直推模式：登记列表 + gas 轮询直推）
    // ---------------------------------------------------------------------

    /// @dev 交易时登记分红候选地址（去重，下标+1 存储，0 表示未登记）
    function _addLpProvider(address adr) private {
        if (adr == address(0)) return;
        if (lpProviderIndex[adr] == 0) {
            lpProviders.push(adr);
            lpProviderIndex[adr] = lpProviders.length;
            emit LpProviderAdded(adr);
        }
    }

    /// @dev 以 gas 上限轮询 lpProviders，按 实时 LP 余额/总供应 直推 USDT。
    /// 每隔 lpRewardInterval 块执行一次；准备金不足或无 LP 总供应时跳过。
    /// 单笔最多遍历列表一圈，游标 currentIndex 跨交易轮转覆盖全部地址。
    function _processLP(uint256 gas) private {
        if (_processingLP) return;
        if (progressLPBlock + lpRewardInterval > block.number) return;
        uint256 totalPair = IDexV2Pair(pair).totalSupply();
        if (totalPair == 0) return;
        uint256 usdtBalance = lpDividendReserve;
        if (usdtBalance < lpRewardCondition) return;
        uint256 shareholderCount = lpProviders.length;
        if (shareholderCount == 0) {
            progressLPBlock = block.number;
            return;
        }

        _processingLP = true;
        uint256 gasUsed;
        uint256 iterations;
        uint256 gasLeft = gasleft();
        uint256 paid;

        while (gasUsed < gas && iterations < shareholderCount) {
            if (currentIndex >= shareholderCount) currentIndex = 0;
            address shareHolder = lpProviders[currentIndex];
            uint256 pairBalance = IDexV2Pair(pair).balanceOf(shareHolder);
            if (pairBalance > 0 && !excludeLpProvider[shareHolder]) {
                uint256 amount = (usdtBalance * pairBalance) / totalPair;
                if (amount > 0 && lpDividendReserve >= amount && usdt.balanceOf(address(this)) >= amount) {
                    lpDividendReserve -= amount;
                    usdt.safeTransfer(shareHolder, amount);
                    totalLpDividendsDistributed += amount;
                    paid += amount;
                    emit DividendPaid(shareHolder, amount, true);
                }
            }
            gasUsed += gasLeft - gasleft();
            gasLeft = gasleft();
            currentIndex++;
            iterations++;
        }

        progressLPBlock = block.number;
        _processingLP = false;
        emit LpDividendProcessed(iterations, paid, lpDividendReserve);
    }

    // ---------------------------------------------------------------------
    // 税费换 USDT / 双边回流
    // ---------------------------------------------------------------------

    /// @notice 把累积的税费代币换成 USDT，按 10:65（营销约 13.33%、LP 分红约 86.67%）分给营销与 LP 分红准备金
    /// @param amount 本次处理代币量，0 表示用 maxSwapPerCall
    /// @param minUsdtOut 最小 USDT 输出，防三明治；keeper 链下计算后传入
    /// @dev 受 maxSwapPerCall、底池余额 1%、swapTaxTokens 三重上限；失败仅发事件。
    /// 分红 USDT 留在准备金，由后续交易触发的 _processLP 直推持有者。
    function processTax(uint256 amount, uint256 minUsdtOut) external onlyKeeper nonReentrant {
        uint256 balance = swapTaxTokens;
        if (balance < swapThreshold) return;
        if (amount == 0 || amount > maxSwapPerCall) amount = maxSwapPerCall;
        uint256 poolCap = balanceOf(pair) / 100;
        if (amount > poolCap) amount = poolCap;
        if (amount > balance) amount = balance;
        if (amount == 0 || amount < swapThreshold) return;

        uint256 received = _swapTax(amount, minUsdtOut);
        if (received == 0) return;
        swapTaxTokens -= amount;

        uint256 marketingAmount = (received * MARKETING_SHARE_BPS) /
            (MARKETING_SHARE_BPS + LP_DIVIDEND_SHARE_BPS);
        uint256 dividendAmount = received - marketingAmount;
        if (marketingAmount > 0) usdt.safeTransfer(marketingWallet, marketingAmount);
        lpDividendReserve += dividendAmount; // 留作分红准备金

        emit TaxProcessed(amount, received, marketingAmount, dividendAmount);
    }

    /// @dev 通过路由卖税换 USDT；_inSwap 期间免税防嵌套，try/catch 兜底
    function _swapTax(uint256 amount, uint256 minUsdtOut) private returns (uint256 received) {
        uint256 before = usdt.balanceOf(address(this));
        address[] memory path = new address[](2);
        path[0] = address(this);
        path[1] = address(usdt);
        _inSwap = true;
        try
            router.swapExactTokensForTokensSupportingFeeOnTransferTokens(
                amount,
                minUsdtOut,
                path,
                address(this),
                block.timestamp
            )
        {
            received = usdt.balanceOf(address(this)) - before;
        } catch {
            emit TaxSwapFailed(amount);
            received = 0;
        }
        _inSwap = false;
    }

    /// @notice 双边回流（双边加池模式）：回流桶留一半代币，另一半换 USDT，
    /// 再 addLiquidity 等比加池，LP 铸给营销钱包。keeper 调用。
    /// @param minUsdtOut 换 U 最小输出，防三明治；可传 0
    /// @dev 只在 swap 之外执行；加池由 pair.mint 更新储备，K 值安全。
    /// 加池后剩余的代币零头退回回流桶下次再用；USDT 零头留合约可 rescue。
    function returnToPool(uint256 minUsdtOut) external onlyKeeper nonReentrant {
        uint256 amount = poolReturnTokens;
        if (amount == 0) return;
        poolReturnTokens = 0;

        uint256 lpTokenAmount = amount / 2; // 留一半代币配对
        uint256 swapAmount = amount - lpTokenAmount; // 另一半换 USDT
        uint256 usdtReceived = _swapTax(swapAmount, minUsdtOut);
        require(usdtReceived > 0, "Return swap failed");

        (uint256 usedToken, uint256 usedUsdt, uint256 liquidity) = router.addLiquidity(
            address(this),
            address(usdt),
            lpTokenAmount,
            usdtReceived,
            0,
            0,
            marketingWallet,
            block.timestamp
        );

        if (lpTokenAmount > usedToken) poolReturnTokens += lpTokenAmount - usedToken;
        emit PoolReturned(usedToken, usedUsdt, liquidity);
    }

    // ---------------------------------------------------------------------
    // 底池每日通缩
    // ---------------------------------------------------------------------

    /// @notice 每满一个周期按 pairBurnBps（默认 1%）把底池代币余额转入黑洞并 sync（任何人可调）
    function burnPairDaily() external nonReentrant {
        require(block.timestamp >= lastPairBurnAt + pairBurnInterval, "Too soon");
        uint256 balance = balanceOf(pair);
        uint256 amount = (balance * pairBurnBps) / BPS;
        lastPairBurnAt = block.timestamp;
        if (amount == 0) return;
        _move(pair, DEAD, amount);
        IDexV2Pair(pair).sync();
        emit PairBurned(amount, balanceOf(pair), block.timestamp);
    }

    // ---------------------------------------------------------------------
    // 每日价格快照与动态卖税
    // ---------------------------------------------------------------------

    /// @notice 每个 UTC 日（北京时间 8 点起）keeper 调用一次，统计跌幅并更新卖税
    /// @dev 相对上次快照价计算跌幅；当天未调用则沿用上一档。价格为储备现货价，
    /// 存在快照时点被操纵风险，故限 keeper 调用并由其准点执行。
    function snapshotPrice() external onlyKeeper {
        uint256 today = block.timestamp / 1 days; // UTC 天起点 = 北京 8 点
        require(today > lastSnapshotDay, "Already today");
        uint256 price = spotPrice();
        uint256 drop = 0;
        if (lastSnapshotPrice > 0 && price < lastSnapshotPrice) {
            drop = ((lastSnapshotPrice - price) * BPS) / lastSnapshotPrice;
        }
        currentDropBps = drop;
        dynamicSellTaxBps = _dynamicSellBps(drop);
        lastSnapshotPrice = price;
        lastSnapshotDay = today;
        emit PriceSnapshotted(price, drop, dynamicSellTaxBps);
    }

    /// @dev 跌幅→卖税线性插值：5%→8%、8%→13%、15%→20%、25%→30%封顶
    function _dynamicSellBps(uint256 dropBps) private pure returns (uint256) {
        if (dropBps < 500) return BASE_TAX_BPS; // 跌<5% 维持基础 5%
        if (dropBps < 800) return 800 + ((dropBps - 500) * 5) / 3; // 5~8% → 8~13%
        if (dropBps < 2500) return dropBps + 500; // 8~25% → 13~30%（斜率1）
        return MAX_DYNAMIC_SELL_BPS; // >=25% 封顶 30%
    }

    // ---------------------------------------------------------------------
    // Owner
    // ---------------------------------------------------------------------

    /// @notice 开盘开关：关闭时禁止 pair 买卖/撤池（owner 免税加池不受影响）
    function setTradingEnabled(bool enabled) external onlyOwner {
        tradingEnabled = enabled;
        emit TradingEnabled(enabled);
    }

    /// @notice 设置基础买卖税率（基点），上限 15%；拆分比例与动态阶梯为常量
    function setTaxes(uint256 buyBps_, uint256 sellBps_) external onlyOwner {
        require(buyBps_ <= MAX_BUY_SELL_TAX_BPS && sellBps_ <= MAX_BUY_SELL_TAX_BPS, "Tax cap");
        buyTaxBps = buyBps_;
        sellTaxBps = sellBps_;
        emit TaxesUpdated(buyBps_, sellBps_);
    }

    /// @notice 撤池税阶梯。默认 180 天内 80%、180~365 天 50%、满 365 天 0。
    /// @param phase1End_ 阶段一结束秒数，须 < phase2End_
    /// @param phase2End_ 阶段二结束秒数，到达后为 0
    /// @param phase1Bps_ 阶段一税率，≤9000 且 ≥ phase2Bps_
    /// @param phase2Bps_ 阶段二税率，≤9000
    function setWithdrawSchedule(
        uint256 phase1End_,
        uint256 phase2End_,
        uint256 phase1Bps_,
        uint256 phase2Bps_
    ) external onlyOwner {
        require(phase1End_ < phase2End_, "Bad schedule");
        require(phase1Bps_ <= MAX_WITHDRAW_BPS && phase2Bps_ <= MAX_WITHDRAW_BPS, "Tax cap");
        require(phase1Bps_ >= phase2Bps_, "Must decrease");
        withdrawPhase1End = phase1End_;
        withdrawPhase2End = phase2End_;
        withdrawPhase1Bps = phase1Bps_;
        withdrawPhase2Bps = phase2Bps_;
        emit WithdrawScheduleUpdated(phase1End_, phase2End_, phase1Bps_, phase2Bps_);
    }

    /// @notice 设置底池通缩比例与周期
    /// @param bps_ 每周期烧底池比例，≤500（5%），默认 100（1%）
    /// @param interval_ 最小间隔，≥6 小时，默认 1 天
    function setPairBurn(uint256 bps_, uint256 interval_) external onlyOwner {
        require(bps_ <= MAX_PAIR_BURN_BPS, "Burn cap");
        require(interval_ >= MIN_PAIR_BURN_INTERVAL, "Interval");
        pairBurnBps = bps_;
        pairBurnInterval = interval_;
        emit PairBurnUpdated(bps_, interval_);
    }

    /// @notice 更换营销钱包（禁止零地址/合约自身/pair）；同时接收回流 LP
    function setMarketingWallet(address wallet_) external onlyOwner {
        require(wallet_ != address(0) && wallet_ != address(this) && wallet_ != pair, "Bad wallet");
        marketingWallet = wallet_;
        emit MarketingWalletUpdated(wallet_);
    }

    /// @notice 更换 keeper；owner 始终拥有 keeper 权限
    function setKeeper(address keeper_) external onlyOwner {
        require(keeper_ != address(0), "Keeper=0");
        keeper = keeper_;
        emit KeeperUpdated(keeper_);
    }

    /// @notice 设置税费换币门槛与单次上限
    function setSwapLimits(uint256 threshold_, uint256 maxPerCall_) external onlyOwner {
        require(threshold_ > 0 && maxPerCall_ > 0, "Zero");
        swapThreshold = threshold_;
        maxSwapPerCall = maxPerCall_;
        emit SwapLimitsUpdated(threshold_, maxPerCall_);
    }

    /// @notice 设置触发 LP 分红的最小 USDT 准备金
    function setLPRewardCondition(uint256 amount_) external onlyOwner {
        lpRewardCondition = amount_;
        emit LpRewardConditionUpdated(amount_);
    }

    /// @notice 设置 LP 分红最小间隔（块数），按约 3 秒/块估算，200 块约 10 分钟
    function setLPRewardInterval(uint256 blocks_) external onlyOwner {
        require(blocks_ > 0, "Interval=0");
        lpRewardInterval = blocks_;
        emit LpRewardIntervalUpdated(blocks_);
    }

    /// @notice 设置 LP 分红排除名单（如锁仓合约）；排除后其份额留作准备金
    function setExcludeLPProvider(address account_, bool excluded_) external onlyOwner {
        excludeLpProvider[account_] = excluded_;
        emit ExcludeLpProviderUpdated(account_, excluded_);
    }

    /// @notice 增删 AMM 交易对名单（多池扩展）
    function setAmmPair(address pair_, bool enabled) external onlyOwner {
        require(pair_ != address(0), "Pair=0");
        isAmmPair[pair_] = enabled;
        emit AmmPairUpdated(pair_, enabled);
    }

    /// @notice 设置免手续费名单；pair 不应加入，否则税费失效
    function setExcludedFromFees(address account, bool excluded) external onlyOwner {
        isExcludedFromFees[account] = excluded;
        emit FeeExclusionUpdated(account, excluded);
    }

    /// @notice 救回误转入的非本币资产；USDT 不得动用分红准备金
    /// @param token_ 代币地址（禁止本币）
    /// @param to 接收地址
    /// @param amount 数量；若为 USDT，转后余额须 ≥ lpDividendReserve
    function rescueERC20(address token_, address to, uint256 amount) external onlyOwner {
        require(token_ != address(this), "Self");
        require(to != address(0), "To=0");
        if (token_ == address(usdt)) {
            require(usdt.balanceOf(address(this)) >= lpDividendReserve + amount, "Reserve");
        }
        IERC20(token_).safeTransfer(to, amount);
        emit Rescued(token_, to, amount);
    }
}