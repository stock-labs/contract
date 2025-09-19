# AptoStock - 基于 Aptos 的币股交易平台

AptoStock 是一个基于 Aptos 区块链构建的去中心化币股交易平台，支持合成股票、DEX交易、杠杆交易、流动性挖矿以及期货期权等衍生品功能。

## 🚀 核心功能

### 1. 价格预言机 (Oracle)
- 提供实时股票价格数据
- 支持多个授权价格数据源
- 自动价格过期检测机制
- 置信度评估系统

### 2. 币股合成 (Synthetic Stocks)
- 使用稳定币（USDT/USDC）合成股票代币
- 150% 抵押比率保证安全性
- 支持主流股票：AAPL、TSLA、MSFT、AMZN、GOOGL 等
- 自动化抵押品管理

### 3. 去中心化交易所 (DEX)
- AMM 自动做市商机制
- 0.3% 交易费用
- 支持币股与稳定币交易对
- 流动性提供者奖励机制

### 4. 流动性挖矿池
- 专业做市商机制
- 自动重平衡功能
- 与 Oracle 价格偏差控制在 1% 以内
- 做市商奖励分配系统

### 5. 杠杆交易
- 最高 2 倍杠杆
- 支持多空双向交易
- 自动强制平仓机制
- 资金费率动态调整

### 6. 稳定币优化交换
- 类似 Curve 的稳定币交换
- 极低滑点交易
- 动态放大系数
- USDT/USDC 高效互换

### 7. 衍生品交易
- 期权合约（看涨/看跌）
- 期货合约
- Black-Scholes 定价模型
- 自动到期结算

## 📁 项目结构

```
AptoStock/
├── sources/
│   ├── oracle.move              # 价格预言机
│   ├── synthetic_stock.move     # 币股合成
│   ├── dex.move                 # DEX 交易所  
│   ├── liquidity_pool.move      # 流动性池
│   ├── leverage_trading.move    # 杠杆交易
│   ├── stable_swap.move         # 稳定币交换
│   ├── derivatives.move         # 衍生品
│   └── stock_types.move         # 股票类型定义
├── scripts/
│   └── deploy.py               # 部署脚本
├── tests/
├── Move.toml                   # Move 项目配置
└── README.md
```

## 🛠️ 技术架构

### 合约模块设计
- **Oracle Module**: 管理价格数据和喂价者授权
- **Synthetic Stock Module**: 处理币股铸造和销毁
- **DEX Module**: 实现 AMM 交易机制
- **Liquidity Pool Module**: 提供做市和重平衡功能
- **Leverage Trading Module**: 管理杠杆头寸和保证金
- **Stable Swap Module**: 优化稳定币交换
- **Derivatives Module**: 处理期权期货合约

### 关键特性
- **类型安全**: 利用 Move 语言的类型系统保证安全
- **资源导向**: 所有资产都是不可复制的资源
- **模块化设计**: 各功能模块独立可组合
- **事件驱动**: 完整的事件日志记录
- **权限控制**: 细粒度的访问控制机制

## 🚀 快速开始

### 环境要求
- Aptos CLI v1.0+
- Move 编译器
- Python 3.8+ (用于部署脚本)

### 1. 克隆项目
```bash
git clone <repository-url>
cd Astocks
```

### 2. 编译合约
```bash
aptos move compile
```

### 3. 部署合约
```bash
# 使用部署脚本
python3 scripts/deploy.py

# 或手动部署
aptos move publish --profile default
```

### 4. 初始化系统
部署脚本会自动完成以下初始化：
- 初始化所有核心模块
- 添加示例股票（AAPL, TSLA, MSFT, AMZN, GOOGL）
- 设置初始价格数据
- 配置管理员权限

## 📊 使用示例

### 合成股票
```bash
# 存入 USDT 作为抵押品
aptos move run --function-id $ADDR::synthetic_stock::deposit_usdt_collateral \
  --type-args $ADDR::stock_types::USDT \
  --args u64:1000000000 # 1000 USDT

# 合成 AAPL 股票代币
aptos move run --function-id $ADDR::synthetic_stock::mint_synthetic_stock \
  --type-args $ADDR::stock_types::AAPL \
  --args address:$ADMIN string:AAPL u64:100000000 bool:true
```

### DEX 交易
```bash
# 创建 AAPL/USDT 交易对
aptos move run --function-id $ADDR::dex::create_pair \
  --type-args $ADDR::stock_types::AAPL $ADDR::stock_types::USDT

# 添加流动性
aptos move run --function-id $ADDR::dex::add_liquidity \
  --type-args $ADDR::stock_types::AAPL $ADDR::stock_types::USDT \
  --args address:$ADMIN u64:1000000000 u64:1000000000 u64:900000000 u64:900000000
```

### 杠杆交易
```bash
# 存入保证金
aptos move run --function-id $ADDR::leverage_trading::deposit_margin \
  --type-args $ADDR::stock_types::USDT \
  --args u64:500000000 bool:true # 500 USDT 保证金

# 开多头头寸
aptos move run --function-id $ADDR::leverage_trading::open_position \
  --args address:$ADMIN string:AAPL u8:1 u64:500000000 u64:2 # 2倍杠杆做多 AAPL
```

## 🏗️ 开发路线图

### Phase 1 - 核心功能 ✅
- [x] 价格预言机
- [x] 币股合成
- [x] DEX 交易
- [x] 流动性挖矿

### Phase 2 - 高级功能 ✅
- [x] 杠杆交易
- [x] 稳定币优化交换
- [x] 期货期权

### Phase 3 - 生态完善 🚧
- [ ] 前端 DApp 界面
- [ ] 移动端支持
- [ ] 更多股票支持
- [ ] 社区治理

### Phase 4 - 扩展功能 📋
- [ ] 跨链桥接
- [ ] NFT 集成
- [ ] AI 量化交易
- [ ] 社交交易功能

## 🔒 安全考虑

### 智能合约安全
- 完整的错误处理机制
- 防重入攻击保护
- 数值溢出检查
- 权限访问控制

### 经济模型安全
- 过抵押机制防范清算风险
- 自动重平衡维持价格稳定性
- 保险基金提供额外保障
- 资金费率调节市场平衡

### 审计建议
建议在主网部署前进行以下审计：
- 智能合约代码审计
- 经济模型验证
- 压力测试
- 安全渗透测试

## 🤝 贡献指南

欢迎贡献代码！请遵循以下步骤：

1. Fork 本仓库
2. 创建功能分支 (`git checkout -b feature/AmazingFeature`)
3. 提交更改 (`git commit -m 'Add some AmazingFeature'`)
4. 推送到分支 (`git push origin feature/AmazingFeature`)
5. 创建 Pull Request

## 📝 许可证

本项目采用 MIT 许可证 - 查看 [LICENSE](LICENSE) 文件了解详情。

## 📞 联系我们

- 项目主页: [GitHub Repository]
- 技术文档: [GitBook Documentation]
- 社区讨论: [Discord Server]
- 邮箱联系: aptostock@example.com

## ⚠️ 免责声明

AptoStock 是一个实验性的 DeFi 项目，涉及金融衍生品交易风险。请用户：

- 仔细阅读并理解所有风险
- 不要投入超过承受能力的资金
- 在主网使用前进行充分测试
- 本项目不构成投资建议

---

**Built with ❤️ on Aptos Blockchain**