/// AptoStock DEX Module
/// 去中心化交易所，支持合成股票交易
module aptostock::dex {
    use std::error;
    use std::signer;
    use std::string::{Self, String};
    use aptos_framework::coin::{Self, Coin};
    use aptos_framework::event;
    use aptos_framework::timestamp;
    use aptos_framework::table::{Self, Table};
    use std::vector;
    use aptos_framework::account;
    use aptostock::oracle;

    /// 错误代码
    const E_NOT_AUTHORIZED: u64 = 1;
    const E_INSUFFICIENT_BALANCE: u64 = 2;
    const E_INVALID_AMOUNT: u64 = 3;
    const E_PAIR_NOT_EXISTS: u64 = 4;
    const E_SLIPPAGE_EXCEEDED: u64 = 5;
    const E_ZERO_AMOUNT: u64 = 6;
    const E_IDENTICAL_TOKENS: u64 = 7;
    const E_INVALID_PAIR: u64 = 8;

    /// 常量
    const TRADING_FEE_BPS: u64 = 30; // 0.3% = 30 basis points
    const BPS_PRECISION: u64 = 10000;
    const MIN_LIQUIDITY: u64 = 1000;

    /// 交易对信息
    struct TradingPair<phantom X, phantom Y> has key {
        reserve_x: u64,
        reserve_y: u64,
        lp_token_supply: u64,
        fee_x: u64,
        fee_y: u64,
        last_price_x: u64,  // X token price in Y token
        last_price_y: u64,  // Y token price in X token
        last_update_timestamp: u64,
    }

    /// DEX 管理器
    struct DexManager has key {
        admin: address,
        oracle_addr: address,
        trading_enabled: bool,
        pairs: Table<String, bool>, // pair_key -> exists
    }

    /// 用户 LP 代币余额
    struct LPBalance<phantom X, phantom Y> has key {
        balance: u64,
    }

    /// 订单簿 (简化版)
    struct OrderBook<phantom X, phantom Y> has key {
        buy_orders: Table<u64, Order>,   // price -> order
        sell_orders: Table<u64, Order>,  // price -> order
        next_order_id: u64,
    }

    /// 订单结构
    struct Order has store {
        user: address,
        amount: u64,
        price: u64,
        timestamp: u64,
        order_id: u64,
    }

    /// 事件结构
    struct SwapEvent has drop, store {
        user: address,
        token_in: String,
        token_out: String,
        amount_in: u64,
        amount_out: u64,
        fee_paid: u64,
    }

    struct LiquidityAddedEvent has drop, store {
        user: address,
        token_x: String,
        token_y: String,
        amount_x: u64,
        amount_y: u64,
        lp_tokens: u64,
    }

    struct LiquidityRemovedEvent has drop, store {
        user: address,
        token_x: String,
        token_y: String,
        amount_x: u64,
        amount_y: u64,
        lp_tokens_burned: u64,
    }

    /// 初始化 DEX
    public entry fun initialize(admin: &signer, oracle_addr: address) {
        let admin_addr = signer::address_of(admin);
        
        move_to(admin, DexManager {
            admin: admin_addr,
            oracle_addr,
            trading_enabled: true,
            pairs: table::new(),
        });
    }

    /// 创建交易对
    public entry fun create_pair<X, Y>(
        admin: &signer,
        initial_x: Coin<X>,
        initial_y: Coin<Y>
    ) acquires DexManager {
        let admin_addr = signer::address_of(admin);
        let dex_manager = borrow_global_mut<DexManager>(admin_addr);
        
        assert!(admin_addr == dex_manager.admin, error::permission_denied(E_NOT_AUTHORIZED));
        
        let pair_key = generate_pair_key<X, Y>();
        assert!(!table::contains(&dex_manager.pairs, pair_key), error::already_exists(E_PAIR_NOT_EXISTS));
        
        let reserve_x = coin::value(&initial_x);
        let reserve_y = coin::value(&initial_y);
        
        assert!(reserve_x > 0 && reserve_y > 0, error::invalid_argument(E_ZERO_AMOUNT));
        
        // 计算初始 LP 代币数量
        let initial_liquidity = math_sqrt(reserve_x * reserve_y) - MIN_LIQUIDITY;
        
        // 创建交易对
        move_to(admin, TradingPair<X, Y> {
            reserve_x,
            reserve_y,
            lp_token_supply: initial_liquidity,
            fee_x: 0,
            fee_y: 0,
            last_price_x: (reserve_y * BPS_PRECISION) / reserve_x,
            last_price_y: (reserve_x * BPS_PRECISION) / reserve_y,
            last_update_timestamp: timestamp::now_seconds(),
        });

        // 创建订单簿
        move_to(admin, OrderBook<X, Y> {
            buy_orders: table::new(),
            sell_orders: table::new(),
            next_order_id: 1,
        });
        
        // 给管理员铸造初始 LP 代币
        move_to(admin, LPBalance<X, Y> {
            balance: initial_liquidity,
        });
        
        table::add(&mut dex_manager.pairs, pair_key, true);
        
        // 销毁初始代币 (简化处理)
        coin::destroy_zero(initial_x);
        coin::destroy_zero(initial_y);
    }

    /// 添加流动性
    public entry fun add_liquidity<X, Y>(
        user: &signer,
        admin_addr: address,
        coin_x: Coin<X>,
        coin_y: Coin<Y>,
        min_x: u64,
        min_y: u64
    ) acquires TradingPair, LPBalance {
        let user_addr = signer::address_of(user);
        let pair = borrow_global_mut<TradingPair<X, Y>>(admin_addr);
        
        let amount_x = coin::value(&coin_x);
        let amount_y = coin::value(&coin_y);
        
        assert!(amount_x >= min_x && amount_y >= min_y, error::invalid_argument(E_SLIPPAGE_EXCEEDED));
        
        // 计算最优添加量
        let (actual_x, actual_y) = if (pair.reserve_x == 0 || pair.reserve_y == 0) {
            (amount_x, amount_y)
        } else {
            let x_for_y = (amount_y * pair.reserve_x) / pair.reserve_y;
            let y_for_x = (amount_x * pair.reserve_y) / pair.reserve_x;
            
            if (x_for_y <= amount_x) {
                (x_for_y, amount_y)
            } else {
                (amount_x, y_for_x)
            }
        };
        
        // 计算 LP 代币数量
        let lp_tokens = if (pair.lp_token_supply == 0) {
            math_sqrt(actual_x * actual_y) - MIN_LIQUIDITY
        } else {
            // 使用手动比较代替 std::cmp::min
            let x_ratio = (actual_x * pair.lp_token_supply) / pair.reserve_x;
            let y_ratio = (actual_y * pair.lp_token_supply) / pair.reserve_y;
            if (x_ratio <= y_ratio) x_ratio else y_ratio
        };
        
        // 更新储备量
        pair.reserve_x = pair.reserve_x + actual_x;
        pair.reserve_y = pair.reserve_y + actual_y;
        pair.lp_token_supply = pair.lp_token_supply + lp_tokens;
        
        // 更新用户 LP 余额
        if (!exists<LPBalance<X, Y>>(user_addr)) {
            move_to(user, LPBalance<X, Y> {
                balance: 0,
            });
        };
        
        let user_lp_balance = borrow_global_mut<LPBalance<X, Y>>(user_addr);
        user_lp_balance.balance = user_lp_balance.balance + lp_tokens;
        
        // 销毁代币 (简化处理)
        coin::destroy_zero(coin_x);
        coin::destroy_zero(coin_y);

        event::emit(LiquidityAddedEvent {
            user: user_addr,
            token_x: type_name<X>(),
            token_y: type_name<Y>(),
            amount_x: actual_x,
            amount_y: actual_y,
            lp_tokens,
        });
    }

    /// 移除流动性
    public entry fun remove_liquidity<X, Y>(
        user: &signer,
        admin_addr: address,
        lp_tokens: u64,
        min_x: u64,
        min_y: u64
    ) acquires TradingPair, LPBalance {
        let user_addr = signer::address_of(user);
        let pair = borrow_global_mut<TradingPair<X, Y>>(admin_addr);
        let user_lp_balance = borrow_global_mut<LPBalance<X, Y>>(user_addr);
        
        assert!(user_lp_balance.balance >= lp_tokens, error::invalid_argument(E_INSUFFICIENT_BALANCE));
        
        // 计算可提取的代币数量
        let amount_x = (lp_tokens * pair.reserve_x) / pair.lp_token_supply;
        let amount_y = (lp_tokens * pair.reserve_y) / pair.lp_token_supply;
        
        assert!(amount_x >= min_x && amount_y >= min_y, error::invalid_argument(E_SLIPPAGE_EXCEEDED));
        
        // 更新储备量和 LP 供应量
        pair.reserve_x = pair.reserve_x - amount_x;
        pair.reserve_y = pair.reserve_y - amount_y;
        pair.lp_token_supply = pair.lp_token_supply - lp_tokens;
        
        // 更新用户 LP 余额
        user_lp_balance.balance = user_lp_balance.balance - lp_tokens;

        event::emit(LiquidityRemovedEvent {
            user: user_addr,
            token_x: type_name<X>(),
            token_y: type_name<Y>(),
            amount_x,
            amount_y,
            lp_tokens_burned: lp_tokens,
        });
    }

    /// X -> Y 交换
    public fun swap_x_to_y<X, Y>(
        user: &signer,
        admin_addr: address,
        coin_x: Coin<X>,
        min_y_out: u64
    ): Coin<Y> acquires TradingPair, DexManager {
        let user_addr = signer::address_of(user);
        let dex_manager = borrow_global<DexManager>(admin_addr);
        
        assert!(dex_manager.trading_enabled, error::permission_denied(E_NOT_AUTHORIZED));
        
        let pair = borrow_global_mut<TradingPair<X, Y>>(admin_addr);
        let amount_x_in = coin::value(&coin_x);
        
        assert!(amount_x_in > 0, error::invalid_argument(E_ZERO_AMOUNT));
        
        // 计算交易费用
        let fee = (amount_x_in * TRADING_FEE_BPS) / BPS_PRECISION;
        let amount_x_after_fee = amount_x_in - fee;
        
        // 计算输出数量 (使用恒定乘积公式)
        let amount_y_out = (amount_x_after_fee * pair.reserve_y) / (pair.reserve_x + amount_x_after_fee);
        
        assert!(amount_y_out >= min_y_out, error::invalid_argument(E_SLIPPAGE_EXCEEDED));
        assert!(amount_y_out < pair.reserve_y, error::invalid_argument(E_INSUFFICIENT_BALANCE));
        
        // 更新储备量
        pair.reserve_x = pair.reserve_x + amount_x_in;
        pair.reserve_y = pair.reserve_y - amount_y_out;
        pair.fee_x = pair.fee_x + fee;
        
        // 更新价格
        pair.last_price_x = (pair.reserve_y * BPS_PRECISION) / pair.reserve_x;
        pair.last_price_y = (pair.reserve_x * BPS_PRECISION) / pair.reserve_y;
        pair.last_update_timestamp = timestamp::now_seconds();
        
        // 销毁输入代币 (简化处理)
        coin::destroy_zero(coin_x);

        event::emit(SwapEvent {
            user: user_addr,
            token_in: type_name<X>(),
            token_out: type_name<Y>(),
            amount_in: amount_x_in,
            amount_out: amount_y_out,
            fee_paid: fee,
        });
        
        // 返回输出代币 (这里简化，实际需要铸造)
        coin::zero<Y>()
    }

    /// Y -> X 交换
    public fun swap_y_to_x<X, Y>(
        user: &signer,
        admin_addr: address,
        coin_y: Coin<Y>,
        min_x_out: u64
    ): Coin<X> acquires TradingPair, DexManager {
        let user_addr = signer::address_of(user);
        let dex_manager = borrow_global<DexManager>(admin_addr);
        
        assert!(dex_manager.trading_enabled, error::permission_denied(E_NOT_AUTHORIZED));
        
        let pair = borrow_global_mut<TradingPair<X, Y>>(admin_addr);
        let amount_y_in = coin::value(&coin_y);
        
        assert!(amount_y_in > 0, error::invalid_argument(E_ZERO_AMOUNT));
        
        let fee = (amount_y_in * TRADING_FEE_BPS) / BPS_PRECISION;
        let amount_y_after_fee = amount_y_in - fee;
        
        let amount_x_out = (amount_y_after_fee * pair.reserve_x) / (pair.reserve_y + amount_y_after_fee);
        
        assert!(amount_x_out >= min_x_out, error::invalid_argument(E_SLIPPAGE_EXCEEDED));
        assert!(amount_x_out < pair.reserve_x, error::invalid_argument(E_INSUFFICIENT_BALANCE));
        
        pair.reserve_y = pair.reserve_y + amount_y_in;
        pair.reserve_x = pair.reserve_x - amount_x_out;
        pair.fee_y = pair.fee_y + fee;
        
        pair.last_price_x = (pair.reserve_y * BPS_PRECISION) / pair.reserve_x;
        pair.last_price_y = (pair.reserve_x * BPS_PRECISION) / pair.reserve_y;
        pair.last_update_timestamp = timestamp::now_seconds();
        
        coin::destroy_zero(coin_y);

        event::emit(SwapEvent {
            user: user_addr,
            token_in: type_name<Y>(),
            token_out: type_name<X>(),
            amount_in: amount_y_in,
            amount_out: amount_x_out,
            fee_paid: fee,
        });
        
        coin::zero<X>()
    }

    /// 获取输出数量估算
    public fun get_amount_out<X, Y>(
        admin_addr: address,
        amount_in: u64,
        x_to_y: bool
    ): u64 acquires TradingPair {
        let pair = borrow_global<TradingPair<X, Y>>(admin_addr);
        
        let fee = (amount_in * TRADING_FEE_BPS) / BPS_PRECISION;
        let amount_after_fee = amount_in - fee;
        
        if (x_to_y) {
            (amount_after_fee * pair.reserve_y) / (pair.reserve_x + amount_after_fee)
        } else {
            (amount_after_fee * pair.reserve_x) / (pair.reserve_y + amount_after_fee)
        }
    }

    /// 辅助函数
    fun generate_pair_key<X, Y>(): String {
        let x_type = type_name<X>();
        let y_type = type_name<Y>();
        
        // 确保一致的键生成
        if (compare_strings(&x_type, &y_type)) {
            string::utf8(b"")  // 简化处理
        } else {
            string::utf8(b"")  // 简化处理
        }
    }

    fun type_name<T>(): String {
        string::utf8(b"") // 简化处理，实际应使用 type_info
    }

    fun compare_strings(s1: &String, s2: &String): bool {
        let bytes1 = string::bytes(s1);
        let bytes2 = string::bytes(s2);
        // 简化比较，实际应该逐字节比較
        vector::length(bytes1) < vector::length(bytes2)
    }

    fun math_sqrt(x: u64): u64 {
        if (x == 0) return 0;
        let z = x;
        let y = (x + 1) / 2;
        // 简化的平方根实现
        if (y >= z) z else y
    }

    // 视图函数
    #[view]
    public fun get_pair_info<X, Y>(admin_addr: address): (u64, u64, u64, u64, u64) acquires TradingPair {
        let pair = borrow_global<TradingPair<X, Y>>(admin_addr);
        (
            pair.reserve_x,
            pair.reserve_y,
            pair.lp_token_supply,
            pair.last_price_x,
            pair.last_price_y
        )
    }

    #[view]
    public fun get_user_lp_balance<X, Y>(user: address): u64 acquires LPBalance {
        if (!exists<LPBalance<X, Y>>(user)) {
            return 0
        };
        
        let lp_balance = borrow_global<LPBalance<X, Y>>(user);
        lp_balance.balance
    }
}