/// AptoStock Liquidity Pool Module
/// 专门处理做市机制和收益分配
module aptostock::liquidity_pool {
    use std::error;
    use std::signer;
    use std::string::{Self, String};
    use aptos_framework::coin::{Self, Coin};
    use aptos_framework::event;
    use aptos_framework::timestamp;
    use aptos_framework::table::{Self, Table};
    use aptostock::oracle;

    /// 错误代码
    const E_NOT_AUTHORIZED: u64 = 1;
    const E_INSUFFICIENT_LIQUIDITY: u64 = 2;
    const E_PRICE_DEVIATION_TOO_HIGH: u64 = 3;
    const E_POOL_NOT_FOUND: u64 = 4;
    const E_INVALID_AMOUNT: u64 = 5;
    const E_REBALANCE_NOT_NEEDED: u64 = 6;

    /// 常量
    const MAX_PRICE_DEVIATION_BPS: u64 = 100; // 1% = 100 basis points
    const BPS_PRECISION: u64 = 10000;
    const REBALANCE_THRESHOLD_BPS: u64 = 50; // 0.5%
    const MAKER_REWARD_BPS: u64 = 20; // 0.2% reward for market makers

    /// 流动性池状态
    struct LiquidityPool<phantom StockToken, phantom StableToken> has key {
        stock_reserve: u64,
        stable_reserve: u64,
        total_lp_supply: u64,
        oracle_addr: address,
        stock_symbol: String,
        accumulated_fees_stock: u64,
        accumulated_fees_stable: u64,
        last_rebalance_timestamp: u64,
        target_price: u64, // Oracle price
        current_price: u64, // AMM price
        maker_rewards_pool: u64,
    }

    /// 做市商信息
    struct MarketMaker has key {
        pools: Table<String, MarketMakerPosition>, // pool_key -> position
        total_rewards_earned: u64,
        last_claim_timestamp: u64,
    }

    /// 做市商头寸
    struct MarketMakerPosition has store, drop {
        stock_provided: u64,
        stable_provided: u64,
        lp_tokens: u64,
        entry_price: u64,
        entry_timestamp: u64,
        rewards_debt: u64, // 已计算奖励债务
    }

    /// 池管理器
    struct PoolManager has key {
        admin: address,
        oracle_addr: address,
        pools: Table<String, bool>, // pool_key -> active
        rebalance_bot: address,
    }

    /// 事件结构
    struct RebalanceEvent has drop, store {
        pool_key: String,
        old_stock_reserve: u64,
        old_stable_reserve: u64,
        new_stock_reserve: u64,
        new_stable_reserve: u64,
        oracle_price: u64,
        rebalancer: address,
    }

    struct MakerRewardEvent has drop, store {
        maker: address,
        pool_key: String,
        reward_amount: u64,
        reward_type: String, // "STOCK" or "STABLE"
    }

    struct ArbitrageEvent has drop, store {
        pool_key: String,
        arbitrager: address,
        profit_amount: u64,
        price_before: u64,
        price_after: u64,
    }

    /// 初始化池管理器
    public entry fun initialize(
        admin: &signer, 
        oracle_addr: address,
        rebalance_bot: address
    ) {
        let admin_addr = signer::address_of(admin);
        
        move_to(admin, PoolManager {
            admin: admin_addr,
            oracle_addr,
            pools: table::new(),
            rebalance_bot,
        });
    }

    /// 创建新的流动性池
    public entry fun create_pool<StockToken, StableToken>(
        admin: &signer,
        stock_symbol: String,
        initial_stock: Coin<StockToken>,
        initial_stable: Coin<StableToken>
    ) acquires PoolManager {
        let admin_addr = signer::address_of(admin);
        let pool_manager = borrow_global_mut<PoolManager>(admin_addr);
        
        assert!(admin_addr == pool_manager.admin, error::permission_denied(E_NOT_AUTHORIZED));
        
        let stock_amount = coin::value(&initial_stock);
        let stable_amount = coin::value(&initial_stable);
        
        assert!(stock_amount > 0 && stable_amount > 0, error::invalid_argument(E_INVALID_AMOUNT));
        
        // 获取当前 Oracle 价格
        let (oracle_price, _) = oracle::get_price(pool_manager.oracle_addr, stock_symbol);
        let current_price = (stable_amount * BPS_PRECISION) / stock_amount;
        
        // 创建流动性池
        let pool_key = generate_pool_key<StockToken, StableToken>();
        let initial_lp_supply = math_sqrt(stock_amount * stable_amount);
        
        move_to(admin, LiquidityPool<StockToken, StableToken> {
            stock_reserve: stock_amount,
            stable_reserve: stable_amount,
            total_lp_supply: initial_lp_supply,
            oracle_addr: pool_manager.oracle_addr,
            stock_symbol,
            accumulated_fees_stock: 0,
            accumulated_fees_stable: 0,
            last_rebalance_timestamp: timestamp::now_seconds(),
            target_price: oracle_price,
            current_price,
            maker_rewards_pool: 0,
        });
        
        table::add(&mut pool_manager.pools, pool_key, true);
        
        // 销毁初始代币
        coin::destroy_zero(initial_stock);
        coin::destroy_zero(initial_stable);
    }

    /// 做市商提供流动性
    public entry fun provide_liquidity<StockToken, StableToken>(
        maker: &signer,
        admin_addr: address,
        stock_coins: Coin<StockToken>,
        stable_coins: Coin<StableToken>
    ) acquires LiquidityPool, MarketMaker {
        let maker_addr = signer::address_of(maker);
        let pool = borrow_global_mut<LiquidityPool<StockToken, StableToken>>(admin_addr);
        
        let stock_amount = coin::value(&stock_coins);
        let stable_amount = coin::value(&stable_coins);
        
        // 计算最优添加比例
        let stock_ratio = (stock_amount * pool.stable_reserve) / pool.stock_reserve;
        let stable_ratio = (stable_amount * pool.stock_reserve) / pool.stable_reserve;
        
        let (actual_stock, actual_stable) = if (stock_ratio <= stable_amount) {
            (stock_amount, stock_ratio)
        } else {
            (stable_ratio, stable_amount)
        };
        
        // 计算 LP 代币数量
        let lp_tokens = if (pool.total_lp_supply == 0) {
            math_sqrt(actual_stock * actual_stable)
        } else {
            let stock_lp = (actual_stock * pool.total_lp_supply) / pool.stock_reserve;
            let stable_lp = (actual_stable * pool.total_lp_supply) / pool.stable_reserve;
            if (stock_lp <= stable_lp) stock_lp else stable_lp
        };
        
        // 更新池储备
        pool.stock_reserve = pool.stock_reserve + actual_stock;
        pool.stable_reserve = pool.stable_reserve + actual_stable;
        pool.total_lp_supply = pool.total_lp_supply + lp_tokens;
        
        // 更新做市商信息
        if (!exists<MarketMaker>(maker_addr)) {
            move_to(maker, MarketMaker {
                pools: table::new(),
                total_rewards_earned: 0,
                last_claim_timestamp: timestamp::now_seconds(),
            });
        };
        
        let maker_info = borrow_global_mut<MarketMaker>(maker_addr);
        let pool_key = generate_pool_key<StockToken, StableToken>();
        
        let position = MarketMakerPosition {
            stock_provided: actual_stock,
            stable_provided: actual_stable,
            lp_tokens,
            entry_price: pool.current_price,
            entry_timestamp: timestamp::now_seconds(),
            rewards_debt: 0,
        };
        
        if (table::contains(&maker_info.pools, pool_key)) {
            let existing_position = table::borrow_mut(&mut maker_info.pools, pool_key);
            existing_position.stock_provided = existing_position.stock_provided + actual_stock;
            existing_position.stable_provided = existing_position.stable_provided + actual_stable;
            existing_position.lp_tokens = existing_position.lp_tokens + lp_tokens;
        } else {
            table::add(&mut maker_info.pools, pool_key, position);
        };
        
        coin::destroy_zero(stock_coins);
        coin::destroy_zero(stable_coins);
    }

    /// 自动重平衡机制
    public entry fun rebalance_pool<StockToken, StableToken>(
        rebalancer: &signer,
        admin_addr: address
    ) acquires PoolManager, LiquidityPool {
        let rebalancer_addr = signer::address_of(rebalancer);
        let pool_manager = borrow_global<PoolManager>(admin_addr);
        
        // 检查授权
        assert!(
            rebalancer_addr == pool_manager.rebalance_bot || rebalancer_addr == pool_manager.admin,
            error::permission_denied(E_NOT_AUTHORIZED)
        );
        
        let pool = borrow_global_mut<LiquidityPool<StockToken, StableToken>>(admin_addr);
        
        // 获取最新 Oracle 价格
        let (oracle_price, _) = oracle::get_price(pool.oracle_addr, pool.stock_symbol);
        let current_amm_price = (pool.stable_reserve * BPS_PRECISION) / pool.stock_reserve;
        
        // 计算价格偏差
        let price_deviation = if (oracle_price > current_amm_price) {
            ((oracle_price - current_amm_price) * BPS_PRECISION) / oracle_price
        } else {
            ((current_amm_price - oracle_price) * BPS_PRECISION) / oracle_price
        };
        
        // 检查是否需要重平衡
        assert!(
            price_deviation > REBALANCE_THRESHOLD_BPS,
            error::invalid_state(E_REBALANCE_NOT_NEEDED)
        );
        
        let old_stock_reserve = pool.stock_reserve;
        let old_stable_reserve = pool.stable_reserve;
        
        // 计算目标储备量 (基于 Oracle 价格)
        let total_value_in_stable = pool.stock_reserve * oracle_price / BPS_PRECISION + pool.stable_reserve;
        let target_stock_value = total_value_in_stable / 2;
        let target_stable_reserve = total_value_in_stable / 2;
        let target_stock_reserve = (target_stock_value * BPS_PRECISION) / oracle_price;
        
        // 更新储备量
        pool.stock_reserve = target_stock_reserve;
        pool.stable_reserve = target_stable_reserve;
        pool.target_price = oracle_price;
        pool.current_price = oracle_price;
        pool.last_rebalance_timestamp = timestamp::now_seconds();
        
        event::emit(RebalanceEvent {
            pool_key: generate_pool_key<StockToken, StableToken>(),
            old_stock_reserve,
            old_stable_reserve,
            new_stock_reserve: target_stock_reserve,
            new_stable_reserve: target_stable_reserve,
            oracle_price,
            rebalancer: rebalancer_addr,
        });
    }

    /// 套利机制
    public fun arbitrage<StockToken, StableToken>(
        arbitrager: &signer,
        admin_addr: address,
        input_coins: Coin<StockToken>,
        min_output: u64
    ): Coin<StableToken> acquires LiquidityPool {
        let arbitrager_addr = signer::address_of(arbitrager);
        let pool = borrow_global_mut<LiquidityPool<StockToken, StableToken>>(admin_addr);
        
        let input_amount = coin::value(&input_coins);
        let price_before = (pool.stable_reserve * BPS_PRECISION) / pool.stock_reserve;
        
        // 使用 AMM 公式计算输出
        let output_amount = (input_amount * pool.stable_reserve) / (pool.stock_reserve + input_amount);
        
        assert!(output_amount >= min_output, error::invalid_argument(E_INSUFFICIENT_LIQUIDITY));
        
        // 更新储备
        pool.stock_reserve = pool.stock_reserve + input_amount;
        pool.stable_reserve = pool.stable_reserve - output_amount;
        
        let price_after = (pool.stable_reserve * BPS_PRECISION) / pool.stock_reserve;
        
        event::emit(ArbitrageEvent {
            pool_key: generate_pool_key<StockToken, StableToken>(),
            arbitrager: arbitrager_addr,
            profit_amount: output_amount,
            price_before,
            price_after,
        });
        
        coin::destroy_zero(input_coins);
        coin::zero<StableToken>()
    }

    /// 做市商奖励分配
    public entry fun distribute_maker_rewards<StockToken, StableToken>(
        admin: &signer,
        admin_addr: address
    ) acquires PoolManager, LiquidityPool {
        let admin_account = signer::address_of(admin);
        let pool_manager = borrow_global<PoolManager>(admin_addr);
        
        assert!(admin_account == pool_manager.admin, error::permission_denied(E_NOT_AUTHORIZED));
        
        let pool = borrow_global_mut<LiquidityPool<StockToken, StableToken>>(admin_addr);
        
        // 计算总奖励 (来自交易费用的一部分)
        let total_reward = pool.accumulated_fees_stable * MAKER_REWARD_BPS / BPS_PRECISION;
        pool.maker_rewards_pool = pool.maker_rewards_pool + total_reward;
        pool.accumulated_fees_stable = pool.accumulated_fees_stable - total_reward;
    }

    /// 做市商领取奖励
    public entry fun claim_maker_rewards<StockToken, StableToken>(
        maker: &signer,
        admin_addr: address
    ) acquires MarketMaker, LiquidityPool {
        let maker_addr = signer::address_of(maker);
        let pool_key = generate_pool_key<StockToken, StableToken>();
        
        let maker_info = borrow_global_mut<MarketMaker>(maker_addr);
        
        assert!(table::contains(&maker_info.pools, pool_key), error::not_found(E_POOL_NOT_FOUND));
        
        let pool = borrow_global_mut<LiquidityPool<StockToken, StableToken>>(admin_addr);
        let position = table::borrow_mut(&mut maker_info.pools, pool_key);
        
        // 计算应得奖励
        let reward_share = position.lp_tokens * BPS_PRECISION / pool.total_lp_supply;
        let pending_rewards = (pool.maker_rewards_pool * reward_share / BPS_PRECISION) - position.rewards_debt;
        
        if (pending_rewards > 0) {
            position.rewards_debt = position.rewards_debt + pending_rewards;
            maker_info.total_rewards_earned = maker_info.total_rewards_earned + pending_rewards;
            maker_info.last_claim_timestamp = timestamp::now_seconds();
            
            event::emit(MakerRewardEvent {
                maker: maker_addr,
                pool_key,
                reward_amount: pending_rewards,
                reward_type: string::utf8(b"STABLE"),
            });
        };
    }

    // 辅助函数
    fun generate_pool_key<StockToken, StableToken>(): String {
        // 简化实现
        string::utf8(b"POOL_KEY")
    }

    fun math_sqrt(x: u64): u64 {
        if (x == 0) return 0;
        let z = x;
        let y = (x + 1) / 2;
        if (y >= z) z else y
    }

    // 视图函数
    #[view]
    public fun get_pool_info<StockToken, StableToken>(admin_addr: address): (u64, u64, u64, u64, u64) acquires LiquidityPool {
        let pool = borrow_global<LiquidityPool<StockToken, StableToken>>(admin_addr);
        (
            pool.stock_reserve,
            pool.stable_reserve,
            pool.total_lp_supply,
            pool.target_price,
            pool.current_price
        )
    }

    #[view]
    public fun get_maker_position<StockToken, StableToken>(
        maker: address,
        pool_key: String
    ): (u64, u64, u64, u64) acquires MarketMaker {
        if (!exists<MarketMaker>(maker)) {
            return (0, 0, 0, 0)
        };
        
        let maker_info = borrow_global<MarketMaker>(maker);
        if (!table::contains(&maker_info.pools, pool_key)) {
            return (0, 0, 0, 0)
        };
        
        let position = table::borrow(&maker_info.pools, pool_key);
        (
            position.stock_provided,
            position.stable_provided,
            position.lp_tokens,
            position.entry_price
        )
    }

    #[view]
    public fun calculate_price_deviation<StockToken, StableToken>(admin_addr: address): u64 acquires LiquidityPool {
        let pool = borrow_global<LiquidityPool<StockToken, StableToken>>(admin_addr);
        let current_amm_price = (pool.stable_reserve * BPS_PRECISION) / pool.stock_reserve;
        
        if (pool.target_price > current_amm_price) {
            ((pool.target_price - current_amm_price) * BPS_PRECISION) / pool.target_price
        } else {
            ((current_amm_price - pool.target_price) * BPS_PRECISION) / pool.target_price
        }
    }
}