/// AptoStock Leverage Trading Module
/// 提供2倍杠杆多空交易功能
module aptostock::leverage_trading {
    use std::error;
    use std::signer;
    use std::string::{Self, String};
    use aptos_framework::coin::{Self, Coin};
    use aptos_framework::event;
    use aptos_framework::timestamp;
    use aptos_framework::table::{Self, Table};
    use std::vector;
    use aptostock::oracle;

    /// 错误代码
    const E_NOT_AUTHORIZED: u64 = 1;
    const E_INSUFFICIENT_COLLATERAL: u64 = 2;
    const E_POSITION_NOT_FOUND: u64 = 3;
    const E_INVALID_AMOUNT: u64 = 4;
    const E_LIQUIDATION_THRESHOLD: u64 = 5;
    const E_INSUFFICIENT_MARGIN: u64 = 6;
    const E_POSITION_ALREADY_EXISTS: u64 = 7;
    const E_INVALID_LEVERAGE: u64 = 8;

    /// 常量
    const MAX_LEVERAGE: u64 = 2; // 2x leverage
    const LIQUIDATION_THRESHOLD_BPS: u64 = 8000; // 80% = liquidation threshold
    const BPS_PRECISION: u64 = 10000;
    const FUNDING_RATE_BPS: u64 = 10; // 0.1% daily funding rate
    const SECONDS_PER_DAY: u64 = 86400;

    /// 持仓方向
    const POSITION_LONG: u8 = 1;
    const POSITION_SHORT: u8 = 2;

    /// 杠杆交易头寸
    struct LeveragePosition has store, drop {
        user: address,
        stock_symbol: String,
        direction: u8, // 1 = long, 2 = short
        collateral_amount: u64,
        position_size: u64,
        entry_price: u64,
        leverage: u64,
        open_timestamp: u64,
        last_funding_payment: u64,
        accumulated_funding: u64,
        margin_ratio: u64,
        position_id: u64,
    }

    /// 杠杆交易管理器
    struct LeverageManager has key {
        admin: address,
        oracle_addr: address,
        positions: Table<u64, LeveragePosition>, // position_id -> position
        user_positions: Table<address, vector<u64>>, // user -> position_ids
        next_position_id: u64,
        total_long_positions: u64,
        total_short_positions: u64,
        insurance_fund: u64,
        trading_enabled: bool,
    }

    /// 用户保证金账户
    struct MarginAccount has key {
        usdt_balance: u64,
        usdc_balance: u64,
        available_margin: u64,
        used_margin: u64,
        unrealized_pnl: u64,
    }

    /// 资金费率池
    struct FundingPool has key {
        total_long_funding: u64,
        total_short_funding: u64,
        daily_funding_rate: u64,
        last_funding_update: u64,
    }

    /// 事件结构
    struct PositionOpenedEvent has drop, store {
        user: address,
        position_id: u64,
        stock_symbol: String,
        direction: u8,
        collateral: u64,
        size: u64,
        entry_price: u64,
        leverage: u64,
    }

    struct PositionClosedEvent has drop, store {
        user: address,
        position_id: u64,
        stock_symbol: String,
        direction: u8,
        exit_price: u64,
        pnl: u64,
        funding_paid: u64,
    }

    struct LiquidationEvent has drop, store {
        user: address,
        position_id: u64,
        liquidation_price: u64,
        liquidator: address,
        penalty: u64,
    }

    struct FundingPaymentEvent has drop, store {
        user: address,
        position_id: u64,
        funding_amount: u64,
        funding_rate: u64,
    }

    /// 初始化杠杆交易管理器
    public entry fun initialize(admin: &signer, oracle_addr: address) {
        let admin_addr = signer::address_of(admin);
        
        move_to(admin, LeverageManager {
            admin: admin_addr,
            oracle_addr,
            positions: table::new(),
            user_positions: table::new(),
            next_position_id: 1,
            total_long_positions: 0,
            total_short_positions: 0,
            insurance_fund: 0,
            trading_enabled: true,
        });

        move_to(admin, FundingPool {
            total_long_funding: 0,
            total_short_funding: 0,
            daily_funding_rate: FUNDING_RATE_BPS,
            last_funding_update: timestamp::now_seconds(),
        });
    }

    /// 存入保证金
    public entry fun deposit_margin<CollateralToken>(
        user: &signer,
        amount: u64,
        coins: Coin<CollateralToken>,
        is_usdt: bool
    ) acquires MarginAccount {
        let user_addr = signer::address_of(user);
        
        assert!(amount > 0, error::invalid_argument(E_INVALID_AMOUNT));
        assert!(coin::value(&coins) >= amount, error::invalid_argument(E_INSUFFICIENT_COLLATERAL));
        
        if (!exists<MarginAccount>(user_addr)) {
            move_to(user, MarginAccount {
                usdt_balance: 0,
                usdc_balance: 0,
                available_margin: 0,
                used_margin: 0,
                unrealized_pnl: 0,
            });
        };
        
        let margin_account = borrow_global_mut<MarginAccount>(user_addr);
        
        if (is_usdt) {
            margin_account.usdt_balance = margin_account.usdt_balance + amount;
        } else {
            margin_account.usdc_balance = margin_account.usdc_balance + amount;
        };
        
        margin_account.available_margin = margin_account.available_margin + amount;
        
        coin::destroy_zero(coins);
    }

    /// 开仓杠杆头寸
    public entry fun open_position(
        user: &signer,
        admin_addr: address,
        stock_symbol: String,
        direction: u8,
        collateral_amount: u64,
        leverage: u64
    ) acquires LeverageManager, MarginAccount {
        let user_addr = signer::address_of(user);
        let manager = borrow_global_mut<LeverageManager>(admin_addr);
        
        assert!(manager.trading_enabled, error::permission_denied(E_NOT_AUTHORIZED));
        assert!(direction == POSITION_LONG || direction == POSITION_SHORT, error::invalid_argument(E_INVALID_AMOUNT));
        assert!(leverage > 0 && leverage <= MAX_LEVERAGE, error::invalid_argument(E_INVALID_LEVERAGE));
        
        // 检查保证金账户
        assert!(exists<MarginAccount>(user_addr), error::not_found(E_INSUFFICIENT_MARGIN));
        let margin_account = borrow_global_mut<MarginAccount>(user_addr);
        assert!(margin_account.available_margin >= collateral_amount, error::invalid_argument(E_INSUFFICIENT_COLLATERAL));
        
        // 获取当前价格
        let (current_price, _) = oracle::get_price(manager.oracle_addr, stock_symbol);
        
        // 计算头寸大小
        let position_size = collateral_amount * leverage;
        let position_id = manager.next_position_id;
        
        // 创建头寸
        let position = LeveragePosition {
            user: user_addr,
            stock_symbol,
            direction,
            collateral_amount,
            position_size,
            entry_price: current_price,
            leverage,
            open_timestamp: timestamp::now_seconds(),
            last_funding_payment: timestamp::now_seconds(),
            accumulated_funding: 0,
            margin_ratio: (collateral_amount * BPS_PRECISION) / position_size,
            position_id,
        };
        
        // 更新管理器状态
        table::add(&mut manager.positions, position_id, position);
        manager.next_position_id = manager.next_position_id + 1;
        
        if (direction == POSITION_LONG) {
            manager.total_long_positions = manager.total_long_positions + position_size;
        } else {
            manager.total_short_positions = manager.total_short_positions + position_size;
        };
        
        // 更新用户头寸列表
        if (table::contains(&manager.user_positions, user_addr)) {
            let user_position_ids = table::borrow_mut(&mut manager.user_positions, user_addr);
            vector::push_back(user_position_ids, position_id);
        } else {
            let new_positions = vector::empty<u64>();
            vector::push_back(&mut new_positions, position_id);
            table::add(&mut manager.user_positions, user_addr, new_positions);
        };
        
        // 更新保证金账户
        margin_account.available_margin = margin_account.available_margin - collateral_amount;
        margin_account.used_margin = margin_account.used_margin + collateral_amount;
        
        event::emit(PositionOpenedEvent {
            user: user_addr,
            position_id,
            stock_symbol,
            direction,
            collateral: collateral_amount,
            size: position_size,
            entry_price: current_price,
            leverage,
        });
    }

    /// 平仓头寸
    public entry fun close_position(
        user: &signer,
        admin_addr: address,
        position_id: u64
    ) acquires LeverageManager, MarginAccount, FundingPool {
        let user_addr = signer::address_of(user);
        let manager = borrow_global_mut<LeverageManager>(admin_addr);
        
        assert!(table::contains(&manager.positions, position_id), error::not_found(E_POSITION_NOT_FOUND));
        let position = table::borrow_mut(&mut manager.positions, position_id);
        assert!(position.user == user_addr, error::permission_denied(E_NOT_AUTHORIZED));
        
        // 获取当前价格
        let (current_price, _) = oracle::get_price(manager.oracle_addr, position.stock_symbol);
        
        // 计算资金费用（避免借用冲突，传入必要字段）
        let last_payment = position.last_funding_payment;
        let pos_size = position.position_size;
        let funding_payment = calculate_funding_payment(last_payment, pos_size, admin_addr);
        
        // 计算 PnL
        let pnl = calculate_pnl(position, current_price);
        
        // 更新保证金账户
        let margin_account = borrow_global_mut<MarginAccount>(user_addr);
        margin_account.used_margin = margin_account.used_margin - position.collateral_amount;
        
        // 计算净收益 (考虑资金费用)
        let net_pnl = if (pnl >= funding_payment) {
            pnl - funding_payment
        } else {
            0 // 避免下溢
        };
        
        margin_account.available_margin = margin_account.available_margin + position.collateral_amount + net_pnl;
        
        // 更新管理器状态
        if (position.direction == POSITION_LONG) {
            manager.total_long_positions = manager.total_long_positions - position.position_size;
        } else {
            manager.total_short_positions = manager.total_short_positions - position.position_size;
        };
        
        event::emit(PositionClosedEvent {
            user: user_addr,
            position_id,
            stock_symbol: position.stock_symbol,
            direction: position.direction,
            exit_price: current_price,
            pnl: net_pnl,
            funding_paid: funding_payment,
        });
        
        // 移除头寸
        table::remove(&mut manager.positions, position_id);
    }

    /// 强制平仓
    public entry fun liquidate_position(
        liquidator: &signer,
        admin_addr: address,
        position_id: u64
    ) acquires LeverageManager, MarginAccount {
        let liquidator_addr = signer::address_of(liquidator);
        let manager = borrow_global_mut<LeverageManager>(admin_addr);
        
        assert!(table::contains(&manager.positions, position_id), error::not_found(E_POSITION_NOT_FOUND));
        let position = table::borrow(&manager.positions, position_id);
        
        // 获取当前价格
        let (current_price, _) = oracle::get_price(manager.oracle_addr, position.stock_symbol);
        
        // 检查是否需要强制平仓
        let current_margin_ratio = calculate_margin_ratio(position, current_price);
        assert!(
            current_margin_ratio < LIQUIDATION_THRESHOLD_BPS,
            error::invalid_state(E_LIQUIDATION_THRESHOLD)
        );
        
        // 计算强制平仓惩罚
        let liquidation_penalty = position.collateral_amount / 10; // 10% penalty
        
        // 更新保险基金
        manager.insurance_fund = manager.insurance_fund + liquidation_penalty;
        
        // 更新被强平用户的保证金账户
        let user_margin_account = borrow_global_mut<MarginAccount>(position.user);
        user_margin_account.used_margin = user_margin_account.used_margin - position.collateral_amount;
        
        // 给强平者奖励
        if (exists<MarginAccount>(liquidator_addr)) {
            let liquidator_margin_account = borrow_global_mut<MarginAccount>(liquidator_addr);
            liquidator_margin_account.available_margin = liquidator_margin_account.available_margin + liquidation_penalty / 2;
        };
        
        event::emit(LiquidationEvent {
            user: position.user,
            position_id,
            liquidation_price: current_price,
            liquidator: liquidator_addr,
            penalty: liquidation_penalty,
        });
        
        // 移除头寸
        table::remove(&mut manager.positions, position_id);
    }

    /// 支付资金费用
    public entry fun pay_funding(
        admin: &signer,
        admin_addr: address
    ) acquires LeverageManager, FundingPool {
        let admin_account = signer::address_of(admin);
        let manager = borrow_global<LeverageManager>(admin_addr);
        assert!(admin_account == manager.admin, error::permission_denied(E_NOT_AUTHORIZED));
        
        let funding_pool = borrow_global_mut<FundingPool>(admin_addr);
        let current_time = timestamp::now_seconds();
        let time_elapsed = current_time - funding_pool.last_funding_update;
        
        if (time_elapsed >= SECONDS_PER_DAY / 24) { // 每小时计算一次
            // 计算资金费率
            let funding_rate = if (manager.total_long_positions > manager.total_short_positions) {
                funding_pool.daily_funding_rate / 24 // 多头支付
            } else {
                0 // 空头支付 (简化处理)
            };
            
            funding_pool.last_funding_update = current_time;
        };
    }

    /// 计算 PnL
    fun calculate_pnl(position: &LeveragePosition, current_price: u64): u64 {
        let price_diff = if (position.direction == POSITION_LONG) {
            if (current_price > position.entry_price) {
                current_price - position.entry_price
            } else {
                return 0 // 亏损情况
            }
        } else {
            if (position.entry_price > current_price) {
                position.entry_price - current_price
            } else {
                return 0 // 亏损情况
            }
        };
        
        (position.position_size * price_diff) / position.entry_price
    }

    /// 计算保证金比率
    fun calculate_margin_ratio(position: &LeveragePosition, current_price: u64): u64 {
        let pnl = calculate_pnl(position, current_price);
        let current_margin = position.collateral_amount + pnl;
        (current_margin * BPS_PRECISION) / position.position_size
    }

    /// 计算资金费用（移除对 LeverageManager 的获取，避免借用冲突）
    fun calculate_funding_payment(last_funding_payment: u64, position_size: u64, admin_addr: address): u64 acquires FundingPool {
        let funding_pool = borrow_global<FundingPool>(admin_addr);
        let current_time = timestamp::now_seconds();
        let time_elapsed = current_time - last_funding_payment;
        let funding_periods = time_elapsed / (SECONDS_PER_DAY / 24);
        if (funding_periods > 0) {
            (position_size * funding_pool.daily_funding_rate * funding_periods) / (BPS_PRECISION * 24)
        } else {
            0
        }
    }

    // 视图函数
    #[view]
    public fun get_position_info(admin_addr: address, position_id: u64): (address, String, u8, u64, u64, u64) acquires LeverageManager {
        let manager = borrow_global<LeverageManager>(admin_addr);
        
        if (!table::contains(&manager.positions, position_id)) {
            return (@0x0, string::utf8(b""), 0, 0, 0, 0)
        };
        
        let position = table::borrow(&manager.positions, position_id);
        (
            position.user,
            position.stock_symbol,
            position.direction,
            position.collateral_amount,
            position.position_size,
            position.entry_price
        )
    }

    #[view]
    public fun get_margin_account(user: address): (u64, u64, u64, u64) acquires MarginAccount {
        if (!exists<MarginAccount>(user)) {
            return (0, 0, 0, 0)
        };
        
        let margin_account = borrow_global<MarginAccount>(user);
        (
            margin_account.usdt_balance + margin_account.usdc_balance,
            margin_account.available_margin,
            margin_account.used_margin,
            margin_account.unrealized_pnl
        )
    }

    #[view]
    public fun get_user_positions(admin_addr: address, user: address): vector<u64> acquires LeverageManager {
        let manager = borrow_global<LeverageManager>(admin_addr);
        
        if (!table::contains(&manager.user_positions, user)) {
            return vector::empty<u64>()
        };
        
        *table::borrow(&manager.user_positions, user)
    }

    #[view]
    public fun calculate_liquidation_price(admin_addr: address, position_id: u64): u64 acquires LeverageManager {
        let manager = borrow_global<LeverageManager>(admin_addr);
        let position = table::borrow(&manager.positions, position_id);
        
        // 简化的强平价格计算
        let margin_threshold = (position.collateral_amount * LIQUIDATION_THRESHOLD_BPS) / BPS_PRECISION;
        
        if (position.direction == POSITION_LONG) {
            position.entry_price - (margin_threshold * position.entry_price) / position.position_size
        } else {
            position.entry_price + (margin_threshold * position.entry_price) / position.position_size
        }
    }
}