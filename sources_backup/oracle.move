/// AptoStock Oracle Module
/// 管理股票价格数据，提供价格预言机服务
module aptostock::oracle {
    use std::error;
    use std::signer;
    use std::string::{Self, String};
    use aptos_framework::event;
    use aptos_framework::timestamp;
    use aptos_framework::table::{Self, Table};
    use aptos_framework::account;

    /// 错误代码
    const E_NOT_AUTHORIZED: u64 = 1;
    const E_PRICE_NOT_FOUND: u64 = 2;
    const E_PRICE_TOO_STALE: u64 = 3;
    const E_INVALID_PRICE: u64 = 4;
    const E_ORACLE_NOT_INITIALIZED: u64 = 5;

    /// 价格数据结构
    struct PriceData has store, drop {
        price: u64,          // 价格 (scaled by 10^8)
        timestamp: u64,      // 更新时间戳
        confidence: u64,     // 置信度
    }

    /// Oracle 全局状态
    struct OracleState has key {
        prices: Table<String, PriceData>,  // 股票代码 -> 价格数据
        authorized_feeders: Table<address, bool>,  // 授权的价格喂价者
        max_price_age: u64,  // 最大价格有效期(秒)
        admin: address,      // 管理员地址
    }

    /// 事件结构
    #[event]
    struct PriceUpdateEvent has drop, store {
        symbol: String,
        price: u64,
        timestamp: u64,
        feeder: address,
    }

    #[event]
    struct FeederAuthorizedEvent has drop, store {
        feeder: address,
        authorized: bool,
    }

    /// 初始化 Oracle
    public entry fun initialize(admin: &signer, max_price_age: u64) {
        let admin_addr = signer::address_of(admin);
        
        // 确保只初始化一次
        assert!(!exists<OracleState>(admin_addr), error::already_exists(E_ORACLE_NOT_INITIALIZED));
        
        move_to(admin, OracleState {
            prices: table::new(),
            authorized_feeders: table::new(),
            max_price_age,
            admin: admin_addr,
        });
    }

    /// 授权价格喂价者
    public entry fun authorize_feeder(
        admin: &signer, 
        feeder: address, 
        authorized: bool
    ) acquires OracleState {
        let admin_addr = signer::address_of(admin);
        let oracle_state = borrow_global_mut<OracleState>(admin_addr);
        
        assert!(admin_addr == oracle_state.admin, error::permission_denied(E_NOT_AUTHORIZED));
        
        if (table::contains(&oracle_state.authorized_feeders, feeder)) {
            *table::borrow_mut(&mut oracle_state.authorized_feeders, feeder) = authorized;
        } else {
            table::add(&mut oracle_state.authorized_feeders, feeder, authorized);
        };

        event::emit(FeederAuthorizedEvent {
            feeder,
            authorized,
        });
    }

    /// 更新价格数据
    public entry fun update_price(
        feeder: &signer,
        oracle_addr: address,
        symbol: String,
        price: u64,
        confidence: u64
    ) acquires OracleState {
        let feeder_addr = signer::address_of(feeder);
        let oracle_state = borrow_global_mut<OracleState>(oracle_addr);
        
        // 检查授权
        assert!(
            table::contains(&oracle_state.authorized_feeders, feeder_addr) &&
            *table::borrow(&oracle_state.authorized_feeders, feeder_addr),
            error::permission_denied(E_NOT_AUTHORIZED)
        );
        
        // 验证价格有效性
        assert!(price > 0, error::invalid_argument(E_INVALID_PRICE));
        
        let current_timestamp = timestamp::now_seconds();
        let price_data = PriceData {
            price,
            timestamp: current_timestamp,
            confidence,
        };
        
        if (table::contains(&oracle_state.prices, symbol)) {
            *table::borrow_mut(&mut oracle_state.prices, symbol) = price_data;
        } else {
            table::add(&mut oracle_state.prices, symbol, price_data);
        };

        event::emit(PriceUpdateEvent {
            symbol,
            price,
            timestamp: current_timestamp,
            feeder: feeder_addr,
        });
    }

    /// 获取价格数据
    public fun get_price(oracle_addr: address, symbol: String): (u64, u64) acquires OracleState {
        let oracle_state = borrow_global<OracleState>(oracle_addr);
        
        assert!(
            table::contains(&oracle_state.prices, symbol),
            error::not_found(E_PRICE_NOT_FOUND)
        );
        
        let price_data = table::borrow(&oracle_state.prices, symbol);
        let current_time = timestamp::now_seconds();
        
        // 检查价格是否过时
        assert!(
            current_time - price_data.timestamp <= oracle_state.max_price_age,
            error::invalid_state(E_PRICE_TOO_STALE)
        );
        
        (price_data.price, price_data.confidence)
    }

    /// 获取价格和时间戳
    public fun get_price_with_timestamp(
        oracle_addr: address, 
        symbol: String
    ): (u64, u64, u64) acquires OracleState {
        let oracle_state = borrow_global<OracleState>(oracle_addr);
        
        assert!(
            table::contains(&oracle_state.prices, symbol),
            error::not_found(E_PRICE_NOT_FOUND)
        );
        
        let price_data = table::borrow(&oracle_state.prices, symbol);
        (price_data.price, price_data.confidence, price_data.timestamp)
    }

    /// 检查价格是否存在且有效
    public fun is_price_valid(oracle_addr: address, symbol: String): bool acquires OracleState {
        if (!exists<OracleState>(oracle_addr)) {
            return false
        };
        
        let oracle_state = borrow_global<OracleState>(oracle_addr);
        
        if (!table::contains(&oracle_state.prices, symbol)) {
            return false
        };
        
        let price_data = table::borrow(&oracle_state.prices, symbol);
        let current_time = timestamp::now_seconds();
        
        current_time - price_data.timestamp <= oracle_state.max_price_age
    }

    /// 检查是否为授权喂价者
    public fun is_authorized_feeder(oracle_addr: address, feeder: address): bool acquires OracleState {
        if (!exists<OracleState>(oracle_addr)) {
            return false
        };
        
        let oracle_state = borrow_global<OracleState>(oracle_addr);
        table::contains(&oracle_state.authorized_feeders, feeder) &&
        *table::borrow(&oracle_state.authorized_feeders, feeder)
    }

    #[view]
    public fun get_oracle_admin(oracle_addr: address): address acquires OracleState {
        let oracle_state = borrow_global<OracleState>(oracle_addr);
        oracle_state.admin
    }

    #[view]
    public fun get_max_price_age(oracle_addr: address): u64 acquires OracleState {
        let oracle_state = borrow_global<OracleState>(oracle_addr);
        oracle_state.max_price_age
    }
}