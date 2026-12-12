# Solidity 智能合约模板库

通用 Solidity 合约模板集合，覆盖 ERC-20 机制代币、交易税与风控、持币/LP 分红、多级推荐、Mint 与通缩、质押、预测竞猜、工厂和链上监控。

所有模板均已移除项目名称、代币品牌和部署钱包地址，只保留通用参数与公共基础设施地址（如 DEX Router、USDT、Chainlink 预言机、黑洞地址），便于直接二次开发。

> 本仓库仅作模板参考。部署前请自行审计、测试并确认全部参数；生产环境建议使用多签管理权限，并对税率、分红、预言机等关键参数设置硬上限。

## 目录结构

```text
contract/
├── ERC20/           ERC-20 代币与交易机制
├── ERC404/          ERC404 混合资产（FT + NFT）
├── ERC415/          ERC415 转账即交易协议
├── ERC721/          ERC721 基础模板
├── ERC1155/         ERC1155 基础模板
├── Staking/         LP / 代币质押
├── Pledge/          代币质押奖励
├── Prediction/      价格预测竞猜
├── Factory/         代币工厂
├── Monitor/         撤池识别与风险监控
└── Others/          create2 等工具合约
```

## ERC-20 机制代币

### 基础

| 合约 | 说明 |
| --- | --- |
| [Basics.sol](contract/ERC20/Basics.sol) | 标准 ERC-20，无任何机制 |
| [RateFreely.sol](contract/ERC20/RateFreely.sol) | 买入、卖出分别设置不同费率并流向不同地址；加池后调用 `setPair` 生效 |

### 交易税与风控

| 合约 | 说明 |
| --- | --- |
| [TaxSplitToken.sol](contract/ERC20/TaxSplitToken.sol) | 综合税改模板：基础买卖税（默认 5%）按黑洞/营销/回流/LP 分红多桶拆分；动态卖税、盈利税、阶梯撤池税、底池周期通缩（默认每日 1%）；双边加池回流；`_processLP` 实时直推 LP 分红 |
| [AntiBotToken.sol](contract/ERC20/AntiBotToken.sol) | Reflection 1% 持币分红（默认）+ 黑/白名单 + 按时间开关交易 + 开盘后前 9 笔买入自动拉黑 |
| [LpRemovalMonitor.sol](contract/Monitor/LpRemovalMonitor.sol) | 带撤池识别与风险处理的代币：买卖税费拆分、LP 分红追踪器、撤池检测与流动性保护 |
| [ERC314Token.sol](contract/ERC20/ERC314Token.sol) | 转账即交易：向合约转入主链币买币，转入代币卖币；交易冷却与流动性锁仓 |

### 持币分红

| 合约 | 说明 |
| --- | --- |
| [HoldDividendBNB.sol](contract/ERC20/HoldDividendBNB.sol) | 持币分红 BNB，另设营销钱包；最低持仓门槛，卖出保留尾数 |
| [RebaseDividend.sol](contract/ERC20/RebaseDividend.sol) | Rebase 持币分红本币 + 营销钱包；开盘前高滑点保护 |
| [HoldDividendToken.txt](contract/ERC20/HoldDividendToken.txt) | 持币分红其他代币（USDT/USDC 等），买卖各 3.5%（千分比 15/5/10/5），含黑/白名单、开盘限时交易、销毁、营销钱包、最低持仓门槛 |
| [BlackholeDividendToken.sol](contract/ERC20/BlackholeDividendToken.sol) | 黑洞分红：向黑洞地址转入代币后按转入数量获得分红资格（资格不可撤销），可配置分红币种 |

### LP 分红与回流

| 合约 | 说明 |
| --- | --- |
| [LPDividend.sol](contract/ERC20/LPDividend.sol) | 加 LP 分红 USDT，十级推荐奖励本币，营销钱包、限购、自动杀区块机器人 |
| [AddUsdtLP.sol](contract/ERC20/AddUsdtLP.sol) | 买卖 10%：3% 销毁、3% 双边回流加池、3% LP 分红准备金、1% 基金会 |
| [LpMiningToken.sol](contract/ERC20/LpMiningToken.sol) | LP 挖矿：按 LP 份额每日产出本币，推荐关系额外奖励 |
| [LpStakingVault.sol](contract/Staking/LpStakingVault.sol) | LP 质押：15 天固定期限、到期一次性 +2% 收益、管理员审核与参数调整 |
| [Pledge/1.sol](contract/Pledge/1.sol) | 新币质押 3 倍计入奖池、按奖池日 0.3%（质押额约 0.9%/日）计息、两级额外推荐奖励、旧币发放收益 |

### 多级推荐

| 合约 | 说明 |
| --- | --- |
| [ReferralDividendToken.sol](contract/ERC20/ReferralDividendToken.sol) | 统一 10% 交易税（2% 回流钱包、2% 营销、6% 五级推荐分红），推荐关系绑定与批量转账 |
| [LPDividend.sol](contract/ERC20/LPDividend.sol) | 推荐关系绑定与十级推荐奖励（与 LP 分红组合） |

### Mint 与通缩

| 合约 | 说明 |
| --- | --- |
| [MintBurnToken.sol](contract/ERC20/MintBurnToken.sol) | 开盘前 Mint 私募；开盘后按周期燃烧底池代币，触发条件与燃烧率可配，剩余阈值自动停止 |
| [TaxSplitToken.sol](contract/ERC20/TaxSplitToken.sol) | 底池周期通缩（默认每日）+ 撤池税 + 动态卖税组合 |

## ERC404 / ERC415

| 合约 | 说明 |
| --- | --- |
| [ERC404.sol](contract/ERC404/ERC404.sol) | ERC404 基础实现，FT 与 NFT 数量联动 |
| [P_ERC404.sol](contract/ERC404/P_ERC404.sol) | ERC404 另一版基础实现 |
| [ExampleERC404.sol](contract/ERC404/ExampleERC404.sol) | ERC404 示例发行合约，含元数据与按 id 生成的属性 |
| [ERC415.sol](contract/ERC415/ERC415.sol) | ERC415 标准：向合约转入主链币获得代币，转入代币换回主链币 |
| [rate.sol](contract/ERC415/rate.sol) | ERC415 + 买卖 4% 滑点（1/4 销毁、1/4 营销、2/4 邀请人）+ 邀请关系绑定 |

## 预测竞猜

| 合约 | 说明 |
| --- | --- |
| [PredictionPool.sol](contract/Prediction/PredictionPool.sol) | 基于 Chainlink 价格的多轮涨跌竞猜；手续费按直推/二代/三代/指定地址分配；支持推荐绑定与轮次结算 |

## 工厂与工具

| 合约 | 说明 |
| --- | --- |
| [TokenFactory.sol](contract/Factory/TokenFactory.sol) | 一键部署标准 ERC-20 并记录创建结果 |
| [create2.sol](contract/Others/create2.sol) | 使用 CREATE2 预计算并部署合约地址 |
| [ERC721/Basics.sol](contract/ERC721/Basics.sol) | 标准 ERC-721 基础模板 |
| [ERC1155/Basics.sol](contract/ERC1155/Basics.sol) | 标准 ERC-1155 基础模板，公开 `mint()` |

## 编译说明

- 依赖 OpenZeppelin 的合约请按 `pragma` 选择版本：低于 `0.8.20` 使用 OpenZeppelin v4，`0.8.20` 及以上使用 v5。
- 建议统一开启优化器：`optimizer = true`，`runs = 200`。
- 部分综合合约（如 `TaxSplitToken`、`MintBurnToken`、`LpMiningToken`、`LpRemovalMonitor`）未开启优化器时字节码会超过 24KB，部署时必须开启优化器或拆分逻辑。
- `TaxSplitToken`、`LpStakingVault`、`RateFreely`、`TokenFactory`、`ExampleERC404` 需要先安装对应版本的 OpenZeppelin。
- `AntiBotToken` 使用 Solidity `0.6.12`，其余合约均为 `0.8.x`。
- `HoldDividendToken.txt` 为单文件源码，编译时可复制为 `.sol` 文件。

## 参数与安全提示

- 所有费率、门槛、推荐层级、分红间隔等参数均应设置硬上限，避免误配置导致资金或税率异常。
- 营销钱包、回流地址、LP 接收地址等建议使用多签，并在部署后确认权限归属。
- 涉及 Chainlink 预言机的合约需确认目标链上的喂价地址与心跳时间。
- 分红类合约需关注准备金不足、循环发放 gas 消耗、排除地址配置等边界情况。
- 撤池税、动态税、盈利税等机制只能在代币侧生效，无法拦截交易对中的主链币/稳定币一侧。

## 更新记录

- 2026-12-12：统一整理机制模板，移除项目名称、代币品牌与部署钱包地址；新增税改、风控、多级推荐、黑洞分红、Mint 通缩、LP 挖矿、ERC314、LP 质押、预测竞猜、工厂和撤池监控模板；修复 `AddUsdtLP` 重复函数与 ERC404 示例导入路径。
- 2026-12-12：逐合约核对注释与实现，修正 `PredictionPool` 推荐绑定/费率/轮空退款/平分池分配、`AntiBotToken` 黑名单生效、`LpStakingVault` 与 `Pledge/1` 计息与领取逻辑，以及税率、周期、名称等注释偏差。

## 交流

区块链 Solidity 智能合约交流 QQ 群：646415507
