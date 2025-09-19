/// AptoStock Derivatives Module
/// 实现期货、期权等衍生品功能的基础结构
module aptostock::derivatives {
    use std::error;
    use std::signer;
    use std::string::{Self, String};
    use std::vector;
    use aptos_framework::coin::{Self, Coin};
    use aptos_framework::event;
    use aptos_framework::timestamp;
    use aptos_framework::table::{Self, Table};
    use aptostock::oracle;

    /// 错误代码
    const E_NOT_AUTHORIZED: u64 = 1;
    const E_INSUFFICIENT_COLLATERAL: u64 = 2;
    const E_CONTRACT_NOT_FOUND: u64 = 3;
    const E_CONTRACT_EXPIRED: u64 = 4;
    const E_INVALID_STRIKE_PRICE: u64 = 5;
    const E_INVALID_EXPIRY: u64 = 6;
    const E_OPTION_NOT_EXERCISABLE: u64 = 7;
    const E_INSUFFICIENT_PREMIUM: u64 = 8;

    /// 常量
    const OPTION_TYPE_CALL: u8 = 1;
    const OPTION_TYPE_PUT: u8 = 2;
    const FUTURE_TYPE_LONG: u8 = 1;
    const FUTURE_TYPE_SHORT: u8 = 2;
    const SECONDS_PER_DAY: u64 = 86400;
    const BPS_PRECISION: u64 = 10000;

    /// 期权合约
    struct OptionContract has store {
        contract_id: u64,
        underlying_symbol: String,
        option_type: u8, // 1 = call, 2 = put
        strike_price: u64,
        expiry_timestamp: u64,
        premium: u64,
        collateral_amount: u64,
        writer: address, // 期权卖方
        holder: address, // 期权买方
        is_exercised: bool,
        is_expired: bool,
        created_at: u64,
    }

    /// 期货合约
    struct FutureContract has store {
        contract_id: u64,
        underlying_symbol: String,
        contract_size: u64,
        settlement_price: u64,
        expiry_timestamp: u64,
        margin_requirement: u64,
        long_party: address,
        short_party: address,
        is_settled: bool,
        created_at: u64,
    }

    /// 衍生品管理器
    struct DerivativesManager has key {
        admin: address,
        oracle_addr: address,
        option_contracts: Table<u64, OptionContract>,
        future_contracts: Table<u64, FutureContract>,
        user_options: Table<address, vector<u64>>, // user -> option_ids
        user_futures: Table<address, vector<u64>>, // user -> future_ids
        next_option_id: u64,
        next_future_id: u64,
        trading_enabled: bool,
        insurance_fund: u64,
    }

    /// 期权定价参数
    struct OptionPricingParams has store {
        volatility: u64, // 波动率 (scaled by 10^4)
        risk_free_rate: u64, // 无风险利率 (scaled by 10^4)
        time_to_expiry: u64, // 到期时间 (秒)
    }

    /// 保证金账户
    struct DerivativesMargin has key {
        total_margin: u64,
        used_margin: u64,
        available_margin: u64,
        unrealized_pnl: u64,
    }

    /// 事件结构
    struct OptionCreatedEvent has drop, store {
        contract_id: u64,
        writer: address,
        underlying_symbol: String,
        option_type: u8,
        strike_price: u64,
        expiry_timestamp: u64,
        premium: u64,
    }

    struct OptionExercisedEvent has drop, store {
        contract_id: u64,
        holder: address,
        exercise_price: u64,
        payout: u64,
    }

    struct FutureCreatedEvent has drop, store {
        contract_id: u64,
        underlying_symbol: String,
        long_party: address,
        short_party: address,
        contract_size: u64,
        settlement_price: u64,
        expiry_timestamp: u64,
    }

    struct FutureSettledEvent has drop, store {
        contract_id: u64,
        settlement_price: u64,
        pnl_long: u64,
        pnl_short: u64,
    }

    /// 初始化衍生品管理器
    public entry fun initialize(admin: &signer, oracle_addr: address) {
        let admin_addr = signer::address_of(admin);
        
        move_to(admin, DerivativesManager {
            admin: admin_addr,
            oracle_addr,
            option_contracts: table::new(),
            future_contracts: table::new(),
            user_options: table::new(),
            user_futures: table::new(),
            next_option_id: 1,
            next_future_id: 1,
            trading_enabled: true,
            insurance_fund: 0,
        });
    }

    /// 创建期权合约 (卖方)
    public entry fun write_option<CollateralToken>(
        writer: &signer,
        admin_addr: address,
        underlying_symbol: String,
        option_type: u8,
        strike_price: u64,
        expiry_timestamp: u64,
        premium: u64,
        collateral_coins: Coin<CollateralToken>
    ) acquires DerivativesManager, DerivativesMargin {
        let writer_addr = signer::address_of(writer);
        let manager = borrow_global_mut<DerivativesManager>(admin_addr);
        
        assert!(manager.trading_enabled, error::permission_denied(E_NOT_AUTHORIZED));
        assert!(option_type == OPTION_TYPE_CALL || option_type == OPTION_TYPE_PUT, error::invalid_argument(E_INVALID_STRIKE_PRICE));
        assert!(expiry_timestamp > timestamp::now_seconds(), error::invalid_argument(E_INVALID_EXPIRY));
        
        let collateral_amount = coin::value(&collateral_coins);
        assert!(collateral_amount > 0, error::invalid_argument(E_INSUFFICIENT_COLLATERAL));
        
        let contract_id = manager.next_option_id;
        
        // 创建期权合约
        let option = OptionContract {
            contract_id,
            underlying_symbol,
            option_type,
            strike_price,
            expiry_timestamp,
            premium,
            collateral_amount,
            writer: writer_addr,
            holder: @0x0, // 尚未有买方
            is_exercised: false,
            is_expired: false,
            created_at: timestamp::now_seconds(),
        };
        
        table::add(&mut manager.option_contracts, contract_id, option);
        manager.next_option_id = manager.next_option_id + 1;
        
        // 更新用户期权列表
        if (table::contains(&manager.user_options, writer_addr)) {
            let user_options = table::borrow_mut(&mut manager.user_options, writer_addr);
            vector::push_back(user_options, contract_id);
        } else {
            let new_options = vector::empty<u64>();
            vector::push_back(&mut new_options, contract_id);
            table::add(&mut manager.user_options, writer_addr, new_options);
        };
        
        // 锁定抵押品
        if (!exists<DerivativesMargin>(writer_addr)) {
            move_to(writer, DerivativesMargin {
                total_margin: 0,
                used_margin: 0,
                available_margin: 0,
                unrealized_pnl: 0,
            });
        };
        
        let margin_account = borrow_global_mut<DerivativesMargin>(writer_addr);
        margin_account.used_margin = margin_account.used_margin + collateral_amount;
        
        coin::destroy_zero(collateral_coins);

        event::emit(OptionCreatedEvent {
            contract_id,
            writer: writer_addr,
            underlying_symbol,
            option_type,
            strike_price,
            expiry_timestamp,
            premium,
        });
    }

    /// 购买期权合约 (买方)
    public entry fun buy_option<PremiumToken>(
        buyer: &signer,
        admin_addr: address,
        contract_id: u64,
        premium_coins: Coin<PremiumToken>
    ) acquires DerivativesManager {
        let buyer_addr = signer::address_of(buyer);
        let manager = borrow_global_mut<DerivativesManager>(admin_addr);
        
        assert!(table::contains(&manager.option_contracts, contract_id), error::not_found(E_CONTRACT_NOT_FOUND));
        let option = table::borrow_mut(&mut manager.option_contracts, contract_id);
        
        assert!(option.holder == @0x0, error::invalid_state(E_CONTRACT_NOT_FOUND)); // 未被购买
        assert!(!option.is_expired, error::invalid_state(E_CONTRACT_EXPIRED));
        
        let premium_paid = coin::value(&premium_coins);
        assert!(premium_paid >= option.premium, error::invalid_argument(E_INSUFFICIENT_PREMIUM));
        
        // 设置期权持有人
        option.holder = buyer_addr;
        
        // 更新买方期权列表
        if (table::contains(&manager.user_options, buyer_addr)) {
            let user_options = table::borrow_mut(&mut manager.user_options, buyer_addr);
            vector::push_back(user_options, contract_id);
        } else {
            let new_options = vector::empty<u64>();
            vector::push_back(&mut new_options, contract_id);
            table::add(&mut manager.user_options, buyer_addr, new_options);
        };
        
        coin::destroy_zero(premium_coins);
    }

    /// 行权期权
    public entry fun exercise_option(
        holder: &signer,
        admin_addr: address,
        contract_id: u64
    ) acquires DerivativesManager, DerivativesMargin {
        let holder_addr = signer::address_of(holder);
        let manager = borrow_global_mut<DerivativesManager>(admin_addr);
        
        assert!(table::contains(&manager.option_contracts, contract_id), error::not_found(E_CONTRACT_NOT_FOUND));
        let option = table::borrow_mut(&mut manager.option_contracts, contract_id);
        
        assert!(option.holder == holder_addr, error::permission_denied(E_NOT_AUTHORIZED));
        assert!(!option.is_exercised, error::invalid_state(E_OPTION_NOT_EXERCISABLE));
        assert!(timestamp::now_seconds() <= option.expiry_timestamp, error::invalid_state(E_CONTRACT_EXPIRED));
        
        // 获取当前价格
        let (current_price, _) = oracle::get_price(manager.oracle_addr, option.underlying_symbol);
        
        // 检查期权是否值得行权
        let is_profitable = if (option.option_type == OPTION_TYPE_CALL) {
            current_price > option.strike_price
        } else {
            current_price < option.strike_price
        };
        
        assert!(is_profitable, error::invalid_state(E_OPTION_NOT_EXERCISABLE));
        
        // 计算收益
        let payout = if (option.option_type == OPTION_TYPE_CALL) {
            (current_price - option.strike_price) * option.collateral_amount / current_price
        } else {
            (option.strike_price - current_price) * option.collateral_amount / option.strike_price
        };
        
        option.is_exercised = true;
        
        // 更新卖方保证金账户
        let writer_margin = borrow_global_mut<DerivativesMargin>(option.writer);
        writer_margin.used_margin = writer_margin.used_margin - option.collateral_amount;
        
        event::emit(OptionExercisedEvent {
            contract_id,
            holder: holder_addr,
            exercise_price: current_price,
            payout,
        });
    }

    /// 创建期货合约
    public entry fun create_future_contract<MarginToken>(
        creator: &signer,
        admin_addr: address,
        underlying_symbol: String,
        contract_size: u64,
        settlement_price: u64,
        expiry_timestamp: u64,
        margin_coins: Coin<MarginToken>
    ) acquires DerivativesManager, DerivativesMargin {
        let creator_addr = signer::address_of(creator);
        let manager = borrow_global_mut<DerivativesManager>(admin_addr);
        
        assert!(manager.trading_enabled, error::permission_denied(E_NOT_AUTHORIZED));
        assert!(expiry_timestamp > timestamp::now_seconds(), error::invalid_argument(E_INVALID_EXPIRY));
        
        let margin_amount = coin::value(&margin_coins);
        let required_margin = contract_size / 10; // 10% margin requirement
        assert!(margin_amount >= required_margin, error::invalid_argument(E_INSUFFICIENT_COLLATERAL));
        
        let contract_id = manager.next_future_id;
        
        // 创建期货合约
        let future = FutureContract {
            contract_id,
            underlying_symbol,
            contract_size,
            settlement_price,
            expiry_timestamp,
            margin_requirement: required_margin,
            long_party: creator_addr,
            short_party: @0x0, // 等待匹配
            is_settled: false,
            created_at: timestamp::now_seconds(),
        };
        
        table::add(&mut manager.future_contracts, contract_id, future);
        manager.next_future_id = manager.next_future_id + 1;
        
        // 更新用户期货列表
        if (table::contains(&manager.user_futures, creator_addr)) {
            let user_futures = table::borrow_mut(&mut manager.user_futures, creator_addr);
            vector::push_back(user_futures, contract_id);
        } else {
            let new_futures = vector::empty<u64>();
            vector::push_back(&mut new_futures, contract_id);
            table::add(&mut manager.user_futures, creator_addr, new_futures);
        };
        
        // 锁定保证金
        if (!exists<DerivativesMargin>(creator_addr)) {
            move_to(creator, DerivativesMargin {
                total_margin: 0,
                used_margin: 0,
                available_margin: 0,
                unrealized_pnl: 0,
            });
        };
        
        let margin_account = borrow_global_mut<DerivativesMargin>(creator_addr);
        margin_account.used_margin = margin_account.used_margin + required_margin;
        
        coin::destroy_zero(margin_coins);
    }

    /// 匹配期货合约 (作为空方加入)
    public entry fun match_future_contract<MarginToken>(
        counterparty: &signer,
        admin_addr: address,
        contract_id: u64,
        margin_coins: Coin<MarginToken>
    ) acquires DerivativesManager, DerivativesMargin {
        let counterparty_addr = signer::address_of(counterparty);
        let manager = borrow_global_mut<DerivativesManager>(admin_addr);
        
        assert!(table::contains(&manager.future_contracts, contract_id), error::not_found(E_CONTRACT_NOT_FOUND));
        let future = table::borrow_mut(&mut manager.future_contracts, contract_id);
        
        assert!(future.short_party == @0x0, error::invalid_state(E_CONTRACT_NOT_FOUND)); // 未被匹配
        assert!(!future.is_settled, error::invalid_state(E_CONTRACT_EXPIRED));
        
        let margin_amount = coin::value(&margin_coins);
        assert!(margin_amount >= future.margin_requirement, error::invalid_argument(E_INSUFFICIENT_COLLATERAL));
        
        future.short_party = counterparty_addr;
        
        // 更新空方期货列表
        if (table::contains(&manager.user_futures, counterparty_addr)) {
            let user_futures = table::borrow_mut(&mut manager.user_futures, counterparty_addr);
            vector::push_back(user_futures, contract_id);
        } else {
            let new_futures = vector::empty<u64>();
            vector::push_back(&mut new_futures, contract_id);
            table::add(&mut manager.user_futures, counterparty_addr, new_futures);
        };
        
        // 锁定保证金
        if (!exists<DerivativesMargin>(counterparty_addr)) {
            move_to(counterparty, DerivativesMargin {
                total_margin: 0,
                used_margin: 0,
                available_margin: 0,
                unrealized_pnl: 0,
            });
        };
        
        let margin_account = borrow_global_mut<DerivativesMargin>(counterparty_addr);
        margin_account.used_margin = margin_account.used_margin + future.margin_requirement;
        
        coin::destroy_zero(margin_coins);

        event::emit(FutureCreatedEvent {
            contract_id,
            underlying_symbol: future.underlying_symbol,
            long_party: future.long_party,
            short_party: counterparty_addr,
            contract_size: future.contract_size,
            settlement_price: future.settlement_price,
            expiry_timestamp: future.expiry_timestamp,
        });
    }

    /// 期货合约到期结算
    public entry fun settle_future_contract(
        admin: &signer,
        admin_addr: address,
        contract_id: u64
    ) acquires DerivativesManager, DerivativesMargin {
        let admin_account = signer::address_of(admin);
        let manager = borrow_global_mut<DerivativesManager>(admin_addr);
        
        assert!(admin_account == manager.admin, error::permission_denied(E_NOT_AUTHORIZED));
        assert!(table::contains(&manager.future_contracts, contract_id), error::not_found(E_CONTRACT_NOT_FOUND));
        
        let future = table::borrow_mut(&mut manager.future_contracts, contract_id);
        assert!(!future.is_settled, error::invalid_state(E_CONTRACT_EXPIRED));
        assert!(timestamp::now_seconds() >= future.expiry_timestamp, error::invalid_state(E_INVALID_EXPIRY));
        
        // 获取结算价格
        let (settlement_price, _) = oracle::get_price(manager.oracle_addr, future.underlying_symbol);
        
        // 计算盈亏
        let price_diff = if (settlement_price > future.settlement_price) {
            settlement_price - future.settlement_price
        } else {
            future.settlement_price - settlement_price
        };
        
        let pnl = (price_diff * future.contract_size) / future.settlement_price;
        let long_party = future.long_party;
        let short_party = future.short_party;
        let margin_req = future.margin_requirement;
        
        // 分别更新多方和空方保证金账户，避免同时传持多个可变借用
        let (pnl_long, pnl_short) = if (settlement_price > future.settlement_price) {
            // 多方盈利
            {
                let long_margin = borrow_global_mut<DerivativesMargin>(long_party);
                long_margin.used_margin = long_margin.used_margin - margin_req;
                long_margin.available_margin = long_margin.available_margin + margin_req + pnl;
            };
            {
                let short_margin = borrow_global_mut<DerivativesMargin>(short_party);
                short_margin.used_margin = short_margin.used_margin - margin_req;
                short_margin.available_margin = if (short_margin.available_margin >= pnl) {
                    short_margin.available_margin + margin_req - pnl
                } else {
                    margin_req
                };
            };
            (pnl, 0)
        } else {
            // 空方盈利
            {
                let short_margin = borrow_global_mut<DerivativesMargin>(short_party);
                short_margin.used_margin = short_margin.used_margin - margin_req;
                short_margin.available_margin = short_margin.available_margin + margin_req + pnl;
            };
            {
                let long_margin = borrow_global_mut<DerivativesMargin>(long_party);
                long_margin.used_margin = long_margin.used_margin - margin_req;
                long_margin.available_margin = if (long_margin.available_margin >= pnl) {
                    long_margin.available_margin + margin_req - pnl
                } else {
                    margin_req
                };
            };
            (0, pnl)
        };
        
        future.is_settled = true;

        event::emit(FutureSettledEvent {
            contract_id,
            settlement_price,
            pnl_long,
            pnl_short,
        });
    }

    /// Black-Scholes 期权定价 (简化版)
    public fun calculate_option_price(
        current_price: u64,
        strike_price: u64,
        time_to_expiry: u64,
        volatility: u64,
        risk_free_rate: u64,
        option_type: u8
    ): u64 {
        // 简化的 Black-Scholes 公式
        // 实际实现需要更复杂的数学计算，包括正态分布函数等
        
        let moneyness = (current_price * BPS_PRECISION) / strike_price;
        let time_value = time_to_expiry * volatility / SECONDS_PER_DAY;
        
        if (option_type == OPTION_TYPE_CALL) {
            if (moneyness > BPS_PRECISION) {
                (current_price - strike_price) + time_value
            } else {
                time_value / 2
            }
        } else {
            if (moneyness < BPS_PRECISION) {
                (strike_price - current_price) + time_value
            } else {
                time_value / 2
            }
        }
    }

    // 视图函数
    #[view]
    public fun get_option_info(admin_addr: address, contract_id: u64): (String, u8, u64, u64, address, address, bool) acquires DerivativesManager {
        let manager = borrow_global<DerivativesManager>(admin_addr);
        
        if (!table::contains(&manager.option_contracts, contract_id)) {
            return (string::utf8(b""), 0, 0, 0, @0x0, @0x0, false)
        };
        
        let option = table::borrow(&manager.option_contracts, contract_id);
        (
            option.underlying_symbol,
            option.option_type,
            option.strike_price,
            option.expiry_timestamp,
            option.writer,
            option.holder,
            option.is_exercised
        )
    }

    #[view]
    public fun get_future_info(admin_addr: address, contract_id: u64): (String, u64, u64, u64, address, address, bool) acquires DerivativesManager {
        let manager = borrow_global<DerivativesManager>(admin_addr);
        
        if (!table::contains(&manager.future_contracts, contract_id)) {
            return (string::utf8(b""), 0, 0, 0, @0x0, @0x0, false)
        };
        
        let future = table::borrow(&manager.future_contracts, contract_id);
        (
            future.underlying_symbol,
            future.contract_size,
            future.settlement_price,
            future.expiry_timestamp,
            future.long_party,
            future.short_party,
            future.is_settled
        )
    }

    #[view]
    public fun get_user_derivatives_margin(user: address): (u64, u64, u64, u64) acquires DerivativesMargin {
        if (!exists<DerivativesMargin>(user)) {
            return (0, 0, 0, 0)
        };
        
        let margin_account = borrow_global<DerivativesMargin>(user);
        (
            margin_account.total_margin,
            margin_account.used_margin,
            margin_account.available_margin,
            margin_account.unrealized_pnl
        )
    }

    #[view]
    public fun get_user_option_contracts(admin_addr: address, user: address): vector<u64> acquires DerivativesManager {
        let manager = borrow_global<DerivativesManager>(admin_addr);
        
        if (!table::contains(&manager.user_options, user)) {
            return vector::empty<u64>()
        };
        
        *table::borrow(&manager.user_options, user)
    }

    #[view]
    public fun get_user_future_contracts(admin_addr: address, user: address): vector<u64> acquires DerivativesManager {
        let manager = borrow_global<DerivativesManager>(admin_addr);
        
        if (!table::contains(&manager.user_futures, user)) {
            return vector::empty<u64>()
        };
        
        *table::borrow(&manager.user_futures, user)
    }
}