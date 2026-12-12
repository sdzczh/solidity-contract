# 合约机制详解

本页逐合约说明税率拆分、资金流向、触发条件、权限与边界。README 保留一行摘要，具体参数以本页和合约源码为准。

- 同步核对日期：2026-12-12
- 百分比与基点：`100 = 1%`、`10000 = 100%`；千分比会单独注明
- 所有税费、门槛、地址均由 owner 或构造参数配置时，部署前务必确认实际取值
- DEX 相关合约默认面向 BSC PancakeSwap V2（Router `0x10ED43...024E`），其他链需替换路由、WETH/USDT 与交易对

## ERC-20 机制代币

### 基础

#### [Basics.sol](contract/ERC20/Basics.sol)

- solc `^0.8.2`，OpenZeppelin ERC-20。
- 构造时向部署者铸造 `1000` 枚，无税费、无 owner、无额外权限。
- 仅作为最小化发行模板。

#### [RateFreely.sol](contract/ERC20/RateFreely.sol)

- solc `^0.8.15`，OpenZeppelin ERC-20 + Ownable，总量 `10000` 枚。
- 买入费率 `15%`，卖出入费率 `5%`，分别转给 `inAddr`、`outAddr`（构造时为部署者）。
- 只有设置 `pair` 后费率才生效；普通钱包间转账免税。
- 流程：加池取得 pair 地址 → 调用 `setPair`。

### 交易税与风控

#### [TaxSplitToken.sol](contract/ERC20/TaxSplitToken.sol)

- solc `0.8.20`，OpenZeppelin v5，主交易对为代币/USDT。
- 基础买卖税默认 `5%`，可调，上限 `15%`。
- 基础税固定拆分（占基础税比例）：`20%` 黑洞销毁、`10%` 营销（换 USDT）、`5%` 双边回流（代币 + USDT 加池）、`65%` LP 分红（换 USDT 直推）。
- 动态卖税：keeper 每个 UTC 日可调用一次 `snapshotPrice`，按相对上次快照的跌幅分档：`<5% → 5%`、`5%~8% → 8%~13%`、`8%~15% → 13%~20%`、`15%~25% → 20%~30%`、`>=25% → 30%` 封顶；超出基础税的部分直接转营销钱包。
- 盈利税 `30%`：按地址买入加权均价判断，仅对“现货价高于成本”的盈利部分征收，税费代币进入回流桶参与双边加池。
- 撤池税：按底池全局创建时间阶梯，`<180 天 80%`、`180~365 天 50%`、`>=365 天 0%`；扣除代币直接转营销。仅能拦截代币一侧。
- 底池通缩：任何人可调用 `burnPairDaily`，默认每 `1 天` 烧掉底池代币余额的 `1%` 并 `sync`；比例上限 `5%`，最小间隔 `6 小时`。
- LP 分红：买卖与普通转账自动登记 LP 候选；每 `200` 块（约 10 分钟）以 `50 万` gas 轮询 `_processLP`，按实时 LP 份额把 USDT 直推钱包，无需 claim，也无 pending 快照。
- 权限：owner 调整税率、地址与参数（均有硬上限），keeper 执行价格快照与税费兑换。

#### [AntiBotToken.sol](contract/ERC20/AntiBotToken.sol)

- solc `0.6.12`，Reflection 持币分红模式，默认税率 `1%`（可调）。
- 开盘：owner 通过 `setPair` 设置交易对（同时加入白名单），`setTime` 设置可买入时间。
- 开盘后前 9 笔非白名单买入地址会被自动拉黑（`counter < kill`，`kill = 10`）。
- 黑名单地址禁止转入转出；owner 可增删黑/白名单。
- `lock(seconds)` 由 owner 主动放弃权限并记录解锁时间；到期后仅原 owner 可调用 `unlock()` 恢复权限。

#### [LpRemovalMonitor.sol](contract/Monitor/LpRemovalMonitor.sol)

- solc `0.8.19`，带 LP 份额追踪与双分红追踪器的代币。
- 买卖基础费各 `3%`（万分比 300）：`1.5%` 回流、`0.5%` NFT 分红、`1%` LP 分红。
- 卖出时另按“本次卖出所得 USDT 超过成本”的盈利部分征收：`5%` 给持有 NFT 的上级（无上级则进 NFT 分红），`10%` 进回流。
- LP 保护：通过 Router 加池时登记该地址 LP 份额；撤池必须是 `tx.origin`、已登记份额不少于撤出量、且不能与加池同一区块，份额不足直接回滚。
- 支持黑/白名单、单钱包上限（默认关闭）、分红 gas 上限 `40 万`；LP 与 NFT 两个 tracker 各分一半 gas 轮询。

#### [ERC314Token.sol](contract/ERC20/ERC314Token.sol)

- solc `0.8.18`，代币自身充当 AMM，计价资产为链上主币（ETH/BNB）。
- 买入：直接向合约转主币；卖出：把代币转给合约。
- 买卖税、销毁比例、初始池占比、钱包上限、冷却时间均由构造参数配置（万分比）。
- 同一地址同一区块禁止两笔交易；两次交易之间需满足 `cooldownSec`。
- 流动性由 `fundAddress` 添加并锁定到指定区块，到期后才能撤出；撤池会关闭交易。
- owner 可开关钱包上限、调整冷却与基金地址。

### 持币分红

#### [HoldDividendBNB.sol](contract/ERC20/HoldDividendBNB.sol)

- solc `0.8.13`，总量 `1000 亿` 枚，分红资产为 BNB。
- 默认税率 `8%`：`6%` 持币分红 + `2%` 营销；白名单外转账与买卖均扣税。
- 参与门槛：持有 `200 万` 枚；合约 BNB 余额达到 `0.001 BNB` 才开始分发。
- 每 `200` 块轮询持币列表，按 gas 上限分批发放 BNB。
- 卖出全部余额时保留 `0.1` 枚在钱包，避免地址被清空后丢失分红登记。
- 合约在有人卖币且税费代币达到总量万分之一时先换 BNB。

#### [RebaseDividend.sol](contract/ERC20/RebaseDividend.sol)

- solc `0.8.7`，Rebase（反射）持币分红，总量 `100 亿` 枚。
- 默认税率 `5%`：`4%` 进入 Rebase 分红（按比例抬升所有持币者余额）、`1%` 营销。
- 开盘前保护：交易未开启时，非白名单买入仅 `1%` 给买家，`99%` 进营销钱包，用于拦截抢跑机器人。
- owner 可调整分红/营销税率、开关交易、维护分红排除名单。

#### [HoldDividendToken.txt](contract/ERC20/HoldDividendToken.txt)

- solc `^0.8.4`，单文件持币分红代币，分红资产为构造时指定的 ERC-20（USDT/USDC 等）。
- 总量 `4200 亿` 枚；买卖各 `3.5%`（千分比 15/5/10/5）：`1.5%` 持币分红、`0.5%` 回流、`1%` 营销、`0.5%` 销毁。
- 持币门槛 `10 亿` 枚；分红 tracker 每 `3600 秒` 处理一次。
- 含黑/白名单、营销钱包、税费兑换阈值与分红排除名单。
- 注意：路由地址默认写死为 BSC 测试网 `0xD99D...50D1`，部署主网前必须替换。

#### [BlackholeDividendToken.sol](contract/ERC20/BlackholeDividendToken.sol)

- solc `^0.8.18`，黑洞分红代币，分红资产由构造参数指定。
- 买/卖税费各由 `fund / LP / reward` 三个桶组成，具体比例由构造参数传入；税费累积后换成本币再按桶分配，reward 桶换成分红币发放。
- 分红资格：把代币直接转入 `0xdead`（且发送方不是合约），tracker 按转入数量登记分红份额；代币进入黑洞后无法取回。
- 支持最小销毁量、钱包上限、交易开关、税费开关等构造配置；owner 可维护白名单与分红排除名单。

### LP 分红与回流

#### [LPDividend.sol](contract/ERC20/LPDividend.sol)

- solc `^0.8.7`，加池分红 USDT，总量与地址由部署参数决定。
- 默认买卖税 `14%`（可调）：
  - `4%` 用于十级推荐：1 级 `0.48%`、2 级 `0.44%`、3 级 `0.42%`、4~10 级各 `0.38%`（均按转账金额计）；层级未填满的份额留在合约。
  - 剩余 `10%` 留在合约，卖出时达到总量万分之一即换 USDT，按 `50% NFT / 10% 营销 / 10% 拉盘 / 30% LP 分红准备金` 分配。
- LP 分红：买入/卖出自动登记 LP 候选；每 `200` 块（约 10 分钟）以 `50 万` gas 轮询，按 LP 份额把 USDT 直推钱包。
- 风控：开盘后前 3 个区块的买入地址自动拉黑；黑名单禁止转出；单钱包持仓上限；普通转账给零余额新地址时自动绑定上级（白名单地址除外）。
- 权限：owner 调整税率、营销/拉盘/NFT 地址、白名单、黑名单与卖出阈值。

#### [AddUsdtLP.sol](contract/ERC20/AddUsdtLP.sol)

- solc `^0.8.13`，买卖双边各收 `10%`：
  - `3%` 直接销毁到黑洞；
  - `3%` 双边回流加池（`1.5%` 代币 + `1.5%` USDT 等值，LP 铸给基金会）；
  - `3%` 换 USDT 后进入分红钱包（LP 分红准备金，由 DApp/后续流程分发）；
  - `1%` 换 USDT 后转基金会。
- 税费代币在卖出且合约余额达到总量万分之一时换成 USDT 并分配；买入不触发兑换。
- 交易开关由首次加池触发；开盘后前 2 个区块的买入地址会被拉黑（池子除外）。
- 权限：owner 维护手续费白名单与黑名单，`claimBalance` / `claimToken` 可提取误转入资产到基金会。

#### [LpMiningToken.sol](contract/ERC20/LpMiningToken.sol)

- solc `^0.8.18`，LP 挖矿代币，`mineRate%` 的总量预置到分红分发合约。
- 产出规则：LP 持有者按 `奖励基数 × 个人 LP / 全网 LP` 获得本币，每地址每 `24 小时` 最多一次；个人 LP 需达到 `minLPHoldAmount`。
- 分发由交易触发，每 `100` 块最多处理一次，单次 gas 上限 `50 万`，轮询 LP 列表。
- 推荐奖励：按 `generations` 层级，1/2/3 级与其余层级分别使用 `fristRate/secondRate/thirdRate/leftRate`，四者之和必须为 `100`；上级需持有 `minInvitorHoldAmount` 才发放。
- 买卖税费各由 fund/LP/burn 三桶组成，每个方向合计必须 `< 25%`；支持空投、杀区块、钱包/交易限制等开关。

#### [LpStakingVault.sol](contract/Staking/LpStakingVault.sol)

- solc `0.8.13`，LP 质押金库（OpenZeppelin v4）。
- 质押：用户授权后转入 LP，每个地址只能有一笔在押订单。
- 管理员 `check` 审核：通过时写入收益基数、设置 `endTime = 当前时间 + 15 天` 并累计全网统计；拒绝时原路退回 LP。
- 到期领取：必须已审核且到期，一次性拿回 LP 本金与 `收益基数 × 102%` 的奖励代币；领取后清零订单并扣减全网统计。
- owner 可调整质押时长、提取误转代币与主链币。

#### [Pledge/1.sol](contract/Pledge/1.sol)

- solc `0.8.13`，新币质押、旧币发收益。
- 单笔质押必须 `> 2000` 枚（18 位精度），质押的新币直接转入 `0x...01`。
- 奖池放大：质押数量按 `3 倍` 计入 `totalAmount` 与剩余可领 `rewardAmount`。
- 计息：日收益率默认 `3‰`（按奖池总量计），即质押额约 `0.9%/日`；收益按整日计算，且不超过剩余可领额度。
- 推荐奖励：直推拿用户本次收益的 `25%`、二代拿 `50%`，为额外发放，不扣减用户自身收益；推荐人需有质押订单。
- 领取后刷新 `lastTime` 并清零待领推荐收益；owner 可调收益率、提取代币、绑定关系由用户自行 `bind`（禁止零地址与自绑定）。

### 多级推荐

#### [ReferralDividendToken.sol](contract/ERC20/ReferralDividendToken.sol)

- solc `^0.8.13`，统一 `10%` 交易税（不区分买卖，普通转账同样扣税）：
  - `2%` 回流钱包、`2%` 营销钱包；
  - `6%` 按五级推荐分配：`2% / 0.5% / 0.5% / 1% / 2%`（转账金额占比），层级不足的余额归营销。
- 推荐绑定：转账给零余额新地址时自动把发送方记为上级；从交易对转出时不绑定。
- owner 可改营销/回流地址、设置交易对、批量转账（批量转账不扣税）。

### Mint 与通缩

#### [MintBurnToken.sol](contract/ERC20/MintBurnToken.sol)

- solc `^0.8.18`，私募 Mint + 周期燃烧底池。
- Mint 阶段：交易未开启且 `enableOffTrade` 为真时，向合约转主币即按 `price`、`amountPerUnits` 铸造；受 `mintLimit` 与合约代币余额限制，多余主币原路退回。
- `launch()` 开启交易并重置燃烧计时。
- 底池燃烧：卖出触发，且距上次燃烧超过 `lpBurnFrequency` 时，烧掉底池代币余额的 `lpBurnRate / 10000`（上限 `1%`）并 `sync`；底池余额低于 `100` 枚时跳过。
- 未到燃烧周期时改为把税费代币换成本币分配；买卖税由 fund/LP/burn 三桶组成。
- 支持杀区块、空投、钱包限制、税率开关等构造配置。

## ERC404 / ERC415

#### [ERC404.sol](contract/ERC404/ERC404.sol) / [P_ERC404.sol](contract/ERC404/P_ERC404.sol)

- solc `^0.8.0`，ERC404 基类实现：ERC-20 与 ERC-721 共用余额，按 `unit = 10^decimals` 兑换，NFT 采用 FILO 队列。
- 两份文件为不同版本的基类实现，均需子合约实现 `tokenURI` 并初始化供应量。
- 适合“同质化份额自动拆分为 NFT”的混合资产场景，属于实验性标准，集成前需自行审计。

#### [ExampleERC404.sol](contract/ERC404/ExampleERC404.sol)

- 继承 `P_ERC404`，名称/符号 `Example 404 / EX404`，精度 18，初始 `10000` 枚（即 10000 个 NFT 单位，unit 为 `1e18`）。
- owner 可设置 `dataURI`、`baseTokenURI`、名称与符号。
- 未设置 `baseTokenURI` 时，按 tokenId 的哈希生成 5 种颜色与 gif 的链上 JSON 元数据。

#### [ERC415.sol](contract/ERC415/ERC415.sol)

- solc `0.8.19`，ERC314 风格“转账即交易”：向合约转主币买入，向合约转代币卖出。
- 构造总量 `2100 万` 枚，其中 `1680 万` 直接作为合约内流动性，其余给 owner；部署即开启交易。
- 无买卖税；单钱包上限默认等于总量（等于不限制），可开关。
- 仅允许 EOA 直接调用；流动性由 `liquidityProvider` 管理并锁定到指定区块。

#### [rate.sol](contract/ERC415/rate.sol)

- solc `0.8.19`，ERC415（ERC314）变体，总量 `1 万亿` 枚，owner 与合约各占一半。
- 买卖各收 `4%`：`1/4` 销毁、`1/4` 营销、`2/4` 邀请人；无邀请人时邀请份额也销毁。
- 邀请关系：向零余额新地址转账时自动绑定发送方为上级；买入不绑定。
- 可开关交易与限额；开启限额时买入按主币金额校验 `_maxWallet`（默认 `0.1 BNB`）。
- 流动性通过 `addLiquidity` 注入并锁定，撤池需到期。

## 预测竞猜

#### [PredictionPool.sol](contract/Prediction/PredictionPool.sol)

- solc `^0.8.0`，基于 Chainlink BNB/USD 喂价的多轮涨跌竞猜。
- 轮次默认 `300 秒`、缓冲 `30 秒`，最低下注 `0.001`（18 位精度，按竞猜币计）。
- 手续费默认 `10%`：市场 `1%`、直推 `5%`、二代 `3%`、三代 `1%`，在结算时按轮次快照费率拆分；缺失的推荐层级份额归市场地址。
- 结算：
  - 正常轮：奖池扣除手续费后按猜中份额分配；手续费按推荐关系入账，可单独领取。
  - 单边下注（轮空）：退还该轮下注本金，并额外按 `failureFee`（默认 `10%`）以“其他币”补偿。
  - 平局：整轮奖池归市场地址。
  - 预言机未调用且超过缓冲期：可退款本金。
- 猜错者也可按 `failureFee` 获得其他币补偿。
- 推荐绑定：用户自行绑定，推荐人必须参与过竞猜；管理员可通过 `setRecommend` 指定。
- 防重入、禁止合约与代理调用；owner 可在暂停状态下调整费率、轮次参数、预言机容忍时间等。

## 工厂与工具

#### [TokenFactory.sol](contract/Factory/TokenFactory.sol)

- solc `^0.8.2`，一键部署标准 ERC-20（`FactoryToken`），固定铸造 `780,000` 枚给调用者，并把新合约地址记录在数组中。

#### [create2.sol](contract/Others/create2.sol)

- solc `^0.8.0`，`Factory.deploy(salt)` 使用 CREATE2 部署 `SimpleWallet`；`getAddress(salt)` 可离线预计算地址。
- `SimpleWallet` 支持 owner 转移、提取余额与自毁。

#### [ERC721/Basics.sol](contract/ERC721/Basics.sol)

- solc `^0.8.4`，OpenZeppelin ERC-721 + URIStorage + Ownable。
- 仅 owner 可 `mint`，tokenId 自增，tokenURI 由 `_baseURI() + tokenId` 拼接；使用前替换 Pinata 网关占位地址。

#### [ERC1155/Basics.sol](contract/ERC1155/Basics.sol)

- solc `^0.8.13`，OpenZeppelin ERC-1155 + Ownable，默认 URI 为 `ipfs://`。
- `mint()` 公开，任何人每次可铸造 `1` 枚 `id = 1`；owner 可修改 URI。
