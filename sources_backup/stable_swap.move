/// AptoStock Stable Swap Module
/// 类似 Curve 的稳定币交换优化，专门处理 USDT/USDC 等稳定币交换
module aptostock::stable_swap {
    use std::error;
    use std::signer;
    use std::string::{Self, String};
    use std::vector;
    use aptos_framework::coin::{Self, Coin};
    use aptos_framework::event;
    use aptos_framework::timestamp;
    use aptos_framework::table::{Self, Table};

    /// 错误代码
    const E_NOT_AUTHORIZED: u64 = 1;
    const E_INSUFFICIENT_LIQUIDITY: u64 = 2;
    const E_INVALID_AMOUNT: u64 = 3;
    const E_SLIPPAGE_EXCEEDED: u64 = 4;
    const E_POOL_NOT_EXISTS: u64 = 5;
    const E_IMBALANCED_POOL: u64 = 6;
    const E_INVALID_TOKEN_INDEX: u64 = 7;

    /// 常量
    const SWAP_FEE_BPS: u64 = 4; // 0.04% swap fee
    const ADMIN_FEE_BPS: u64 = 5000; // 50% of swap fees go to admin
    const BPS_PRECISION: u64 = 10000;
    const A_PRECISION: u64 = 100; // Amplification coefficient precision
    const MIN_RAMP_TIME: u64 = 86400; // 1 day minimum ramp time

    /// 稳定币交换池
    struct StablePool<phantom TokenA, phantom TokenB> has key {
        /// 池中的代币储备
        reserve_a: u64,
        reserve_b: u64,
        
        /// LP 代币总供应量
        total_lp_supply: u64,
        
        /// 放大系数 (用于稳定币曲线)
        amplification_coefficient: u64,
        future_a: u64,
        initial_a_time: u64,
        future_a_time: u64,
        
        /// 费用累计
        admin_fee_a: u64,
        admin_fee_b: u64,
        
        /// 池的基本信息
        pool_name: String,
        created_at: u64,
        
        /// 是否暂停交易
        is_paused: bool,
    }

    /// 稳定币交换管理器
    struct StableSwapManager has key {
        admin: address,
        pools: Table<String, bool>, // pool_name -> active
        total_pools: u64,
    }

    /// 用户 LP 代币余额
    struct LPTokenBalance<phantom TokenA, phantom TokenB> has key {
        balance: u64,
        rewards_debt: u64,
    }

    /// 路由信息
    struct SwapRoute has store {
        path: vector<String>, // 代币路径
        pools: vector<String>, // 池路径
        expected_output: u64,
        min_output: u64,
    }

    /// 事件结构
    struct SwapEvent has drop, store {
        user: address,
        token_in: String,
        token_out: String,
        amount_in: u64,
        amount_out: u64,
        fee_paid: u64,
        pool_name: String,
    }

    struct LiquidityEvent has drop, store {
        user: address,
        pool_name: String,
        action: String, // "ADD" or "REMOVE"
        token_a_amount: u64,
        token_b_amount: u64,
        lp_tokens: u64,
    }

    struct PoolRebalanceEvent has drop, store {
        pool_name: String,
        old_a: u64,
        new_a: u64,
        ramp_start_time: u64,
        ramp_end_time: u64,
    }

    /// 初始化稳定币交换管理器
    public entry fun initialize(admin: &signer) {
        let admin_addr = signer::address_of(admin);
        
        move_to(admin, StableSwapManager {
            admin: admin_addr,
            pools: table::new(),
            total_pools: 0,
        });
    }

    /// 创建稳定币交换池
    public entry fun create_stable_pool<TokenA, TokenB>(
        admin: &signer,
        pool_name: String,
        amplification_coefficient: u64,
        initial_a: Coin<TokenA>,
        initial_b: Coin<TokenB>
    ) acquires StableSwapManager {
        let admin_addr = signer::address_of(admin);
        let manager = borrow_global_mut<StableSwapManager>(admin_addr);
        
        assert!(admin_addr == manager.admin, error::permission_denied(E_NOT_AUTHORIZED));
        assert!(!table::contains(&manager.pools, pool_name), error::already_exists(E_POOL_NOT_EXISTS));
        
        let reserve_a = coin::value(&initial_a);
        let reserve_b = coin::value(&initial_b);
        
        assert!(reserve_a > 0 && reserve_b > 0, error::invalid_argument(E_INVALID_AMOUNT));
        
        // 计算初始 LP 代币供应量 (使用几何平均)
        let initial_lp_supply = math_sqrt(reserve_a * reserve_b);
        
        // 创建稳定币池
        move_to(admin, StablePool<TokenA, TokenB> {
            reserve_a,
            reserve_b,
            total_lp_supply: initial_lp_supply,
            amplification_coefficient,
            future_a: amplification_coefficient,
            initial_a_time: timestamp::now_seconds(),
            future_a_time: timestamp::now_seconds(),
            admin_fee_a: 0,
            admin_fee_b: 0,
            pool_name,
            created_at: timestamp::now_seconds(),
            is_paused: false,
        });

        // 给管理员初始 LP 代币
        move_to(admin, LPTokenBalance<TokenA, TokenB> {
            balance: initial_lp_supply,
            rewards_debt: 0,
        });
        
        table::add(&mut manager.pools, pool_name, true);
        manager.total_pools = manager.total_pools + 1;
        
        coin::destroy_zero(initial_a);
        coin::destroy_zero(initial_b);
    }

    /// 稳定币交换 (A -> B)
    public fun swap_a_to_b<TokenA, TokenB>(
        user: &signer,
        admin_addr: address,
        coin_a: Coin<TokenA>,
        min_out: u64
    ): Coin<TokenB> acquires StablePool {
        let user_addr = signer::address_of(user);
        let pool = borrow_global_mut<StablePool<TokenA, TokenB>>(admin_addr);
        
        assert!(!pool.is_paused, error::permission_denied(E_NOT_AUTHORIZED));
        
        let amount_in = coin::value(&coin_a);
        assert!(amount_in > 0, error::invalid_argument(E_INVALID_AMOUNT));
        
        // 使用稳定币曲线公式计算输出
        let current_a = get_current_a(pool);
        let amount_out = get_dy(pool.reserve_a, pool.reserve_b, amount_in, current_a);
        
        // 扣除交易费用
        let fee = (amount_out * SWAP_FEE_BPS) / BPS_PRECISION;
        let amount_out_after_fee = amount_out - fee;
        
        assert!(amount_out_after_fee >= min_out, error::invalid_argument(E_SLIPPAGE_EXCEEDED));
        assert!(amount_out_after_fee < pool.reserve_b, error::invalid_argument(E_INSUFFICIENT_LIQUIDITY));
        
        // 计算管理员费用
        let admin_fee = (fee * ADMIN_FEE_BPS) / BPS_PRECISION;
        
        // 更新池储备
        pool.reserve_a = pool.reserve_a + amount_in;
        pool.reserve_b = pool.reserve_b - amount_out_after_fee;
        pool.admin_fee_b = pool.admin_fee_b + admin_fee;
        
        coin::destroy_zero(coin_a);

        event::emit(SwapEvent {
            user: user_addr,
            token_in: string::utf8(b"TokenA"),
            token_out: string::utf8(b"TokenB"),
            amount_in,
            amount_out: amount_out_after_fee,
            fee_paid: fee,
            pool_name: pool.pool_name,
        });
        
        coin::zero<TokenB>()
    }

    /// 稳定币交换 (B -> A)
    public fun swap_b_to_a<TokenA, TokenB>(
        user: &signer,
        admin_addr: address,
        coin_b: Coin<TokenB>,
        min_out: u64
    ): Coin<TokenA> acquires StablePool {
        let user_addr = signer::address_of(user);
        let pool = borrow_global_mut<StablePool<TokenA, TokenB>>(admin_addr);
        
        assert!(!pool.is_paused, error::permission_denied(E_NOT_AUTHORIZED));
        
        let amount_in = coin::value(&coin_b);
        assert!(amount_in > 0, error::invalid_argument(E_INVALID_AMOUNT));
        
        let current_a = get_current_a(pool);
        let amount_out = get_dy(pool.reserve_b, pool.reserve_a, amount_in, current_a);
        
        let fee = (amount_out * SWAP_FEE_BPS) / BPS_PRECISION;
        let amount_out_after_fee = amount_out - fee;
        
        assert!(amount_out_after_fee >= min_out, error::invalid_argument(E_SLIPPAGE_EXCEEDED));
        assert!(amount_out_after_fee < pool.reserve_a, error::invalid_argument(E_INSUFFICIENT_LIQUIDITY));
        
        let admin_fee = (fee * ADMIN_FEE_BPS) / BPS_PRECISION;
        
        pool.reserve_b = pool.reserve_b + amount_in;
        pool.reserve_a = pool.reserve_a - amount_out_after_fee;
        pool.admin_fee_a = pool.admin_fee_a + admin_fee;
        
        coin::destroy_zero(coin_b);

        event::emit(SwapEvent {
            user: user_addr,
            token_in: string::utf8(b"TokenB"),
            token_out: string::utf8(b"TokenA"),
            amount_in,
            amount_out: amount_out_after_fee,
            fee_paid: fee,
            pool_name: pool.pool_name,
        });
        
        coin::zero<TokenA>()
    }

    /// 添加流动性
    public entry fun add_liquidity<TokenA, TokenB>(
        user: &signer,
        admin_addr: address,
        coin_a: Coin<TokenA>,
        coin_b: Coin<TokenB>,
        min_lp_out: u64
    ) acquires StablePool, LPTokenBalance {
        let user_addr = signer::address_of(user);
        let pool = borrow_global_mut<StablePool<TokenA, TokenB>>(admin_addr);
        
        let amount_a = coin::value(&coin_a);
        let amount_b = coin::value(&coin_b);
        
        assert!(amount_a > 0 || amount_b > 0, error::invalid_argument(E_INVALID_AMOUNT));
        
        // 计算 LP 代币数量 (使用稳定币曲线)
        let current_a = get_current_a(pool);
        let lp_tokens = calculate_lp_tokens_for_deposit(pool, amount_a, amount_b, current_a);
        
        assert!(lp_tokens >= min_lp_out, error::invalid_argument(E_SLIPPAGE_EXCEEDED));
        
        // 更新池储备
        pool.reserve_a = pool.reserve_a + amount_a;
        pool.reserve_b = pool.reserve_b + amount_b;
        pool.total_lp_supply = pool.total_lp_supply + lp_tokens;
        
        // 更新用户 LP 余额
        if (!exists<LPTokenBalance<TokenA, TokenB>>(user_addr)) {
            move_to(user, LPTokenBalance<TokenA, TokenB> {
                balance: 0,
                rewards_debt: 0,
            });
        };
        
        let user_lp_balance = borrow_global_mut<LPTokenBalance<TokenA, TokenB>>(user_addr);
        user_lp_balance.balance = user_lp_balance.balance + lp_tokens;
        
        coin::destroy_zero(coin_a);
        coin::destroy_zero(coin_b);

        event::emit(LiquidityEvent {
            user: user_addr,
            pool_name: pool.pool_name,
            action: string::utf8(b"ADD"),
            token_a_amount: amount_a,
            token_b_amount: amount_b,
            lp_tokens,
        });
    }

    /// 移除流动性
    public entry fun remove_liquidity<TokenA, TokenB>(
        user: &signer,
        admin_addr: address,
        lp_tokens: u64,
        min_a_out: u64,
        min_b_out: u64
    ) acquires StablePool, LPTokenBalance {
        let user_addr = signer::address_of(user);
        let pool = borrow_global_mut<StablePool<TokenA, TokenB>>(admin_addr);
        let user_lp_balance = borrow_global_mut<LPTokenBalance<TokenA, TokenB>>(user_addr);
        
        assert!(user_lp_balance.balance >= lp_tokens, error::invalid_argument(E_INSUFFICIENT_LIQUIDITY));
        
        // 计算可提取的代币数量
        let share = (lp_tokens * BPS_PRECISION) / pool.total_lp_supply;
        let amount_a = (pool.reserve_a * share) / BPS_PRECISION;
        let amount_b = (pool.reserve_b * share) / BPS_PRECISION;
        
        assert!(amount_a >= min_a_out && amount_b >= min_b_out, error::invalid_argument(E_SLIPPAGE_EXCEEDED));
        
        // 更新池状态
        pool.reserve_a = pool.reserve_a - amount_a;
        pool.reserve_b = pool.reserve_b - amount_b;
        pool.total_lp_supply = pool.total_lp_supply - lp_tokens;
        
        // 更新用户 LP 余额
        user_lp_balance.balance = user_lp_balance.balance - lp_tokens;

        event::emit(LiquidityEvent {
            user: user_addr,
            pool_name: pool.pool_name,
            action: string::utf8(b"REMOVE"),
            token_a_amount: amount_a,
            token_b_amount: amount_b,
            lp_tokens,
        });
    }

    /// 调整放大系数 (管理员功能)
    public entry fun ramp_a<TokenA, TokenB>(
        admin: &signer,
        admin_addr: address,
        future_a: u64,
        future_time: u64
    ) acquires StableSwapManager, StablePool {
        let admin_account = signer::address_of(admin);
        let manager = borrow_global<StableSwapManager>(admin_addr);
        assert!(admin_account == manager.admin, error::permission_denied(E_NOT_AUTHORIZED));
        
        let pool = borrow_global_mut<StablePool<TokenA, TokenB>>(admin_addr);
        let current_time = timestamp::now_seconds();
        
        assert!(future_time >= current_time + MIN_RAMP_TIME, error::invalid_argument(E_INVALID_AMOUNT));
        
        let old_a = get_current_a(pool);
        pool.initial_a_time = current_time;
        pool.future_a_time = future_time;
        pool.amplification_coefficient = old_a;
        pool.future_a = future_a;

        event::emit(PoolRebalanceEvent {
            pool_name: pool.pool_name,
            old_a,
            new_a: future_a,
            ramp_start_time: current_time,
            ramp_end_time: future_time,
        });
    }

    /// 获取当前放大系数
    fun get_current_a<TokenA, TokenB>(pool: &StablePool<TokenA, TokenB>): u64 {
        let current_time = timestamp::now_seconds();
        
        if (current_time >= pool.future_a_time) {
            pool.future_a
        } else if (current_time <= pool.initial_a_time) {
            pool.amplification_coefficient
        } else {
            let time_elapsed = current_time - pool.initial_a_time;
            let total_time = pool.future_a_time - pool.initial_a_time;
            
            if (pool.future_a > pool.amplification_coefficient) {
                let a_diff = pool.future_a - pool.amplification_coefficient;
                pool.amplification_coefficient + (a_diff * time_elapsed) / total_time
            } else {
                let a_diff = pool.amplification_coefficient - pool.future_a;
                pool.amplification_coefficient - (a_diff * time_elapsed) / total_time
            }
        }
    }

    /// 计算稳定币交换输出 (使用 Curve 的 StableSwap 公式)
    fun get_dy(x: u64, y: u64, dx: u64, a: u64): u64 {
        // 简化的稳定币曲线公式
        // 实际实现需要更复杂的数学计算
        let new_x = x + dx;
        let k = x * y;
        let new_y = k / new_x;
        
        if (y > new_y) {
            y - new_y
        } else {
            0
        }
    }

    /// 计算添加流动性获得的 LP 代币数量
    fun calculate_lp_tokens_for_deposit<TokenA, TokenB>(
        pool: &StablePool<TokenA, TokenB>,
        amount_a: u64,
        amount_b: u64,
        _a: u64
    ): u64 {
        if (pool.total_lp_supply == 0) {
            math_sqrt(amount_a * amount_b)
        } else {
            let share_a = if (pool.reserve_a > 0) {
                (amount_a * pool.total_lp_supply) / pool.reserve_a
            } else { 0 };
            
            let share_b = if (pool.reserve_b > 0) {
                (amount_b * pool.total_lp_supply) / pool.reserve_b
            } else { 0 };
            
            if (share_a <= share_b && share_a > 0) share_a else share_b
        }
    }

    /// 数学辅助函数
    fun math_sqrt(x: u64): u64 {
        if (x == 0) return 0;
        let z = x;
        let y = (x + 1) / 2;
        if (y >= z) z else y
    }

    // 视图函数
    #[view]
    public fun get_pool_info<TokenA, TokenB>(admin_addr: address): (u64, u64, u64, u64, bool) acquires StablePool {
        let pool = borrow_global<StablePool<TokenA, TokenB>>(admin_addr);
        (
            pool.reserve_a,
            pool.reserve_b,
            pool.total_lp_supply,
            get_current_a(pool),
            pool.is_paused
        )
    }

    #[view]
    public fun get_swap_quote<TokenA, TokenB>(
        admin_addr: address,
        amount_in: u64,
        a_to_b: bool
    ): u64 acquires StablePool {
        let pool = borrow_global<StablePool<TokenA, TokenB>>(admin_addr);
        let current_a = get_current_a(pool);
        
        let amount_out = if (a_to_b) {
            get_dy(pool.reserve_a, pool.reserve_b, amount_in, current_a)
        } else {
            get_dy(pool.reserve_b, pool.reserve_a, amount_in, current_a)
        };
        
        // 扣除费用
        amount_out - (amount_out * SWAP_FEE_BPS) / BPS_PRECISION
    }

    #[view]
    public fun get_user_lp_balance<TokenA, TokenB>(user: address): u64 acquires LPTokenBalance {
        if (!exists<LPTokenBalance<TokenA, TokenB>>(user)) {
            return 0
        };
        
        let lp_balance = borrow_global<LPTokenBalance<TokenA, TokenB>>(user);
        lp_balance.balance
    }
}