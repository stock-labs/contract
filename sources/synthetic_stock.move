/// AptoStock Synthetic Stock Module - Simplified
/// 简化的合成股票模块，专注核心功能
module aptostock::synthetic_stock {
    use std::error;
    use std::signer;
    use std::string::String;
    use aptos_framework::event;
    use aptos_framework::timestamp;
    use aptos_framework::table::{Self, Table};
    use aptostock::oracle;

    /// 错误代码
    const E_NOT_AUTHORIZED: u64 = 1;
    const E_INSUFFICIENT_COLLATERAL: u64 = 2;
    const E_INVALID_SYMBOL: u64 = 3;
    const E_STOCK_NOT_SUPPORTED: u64 = 4;
    const E_INVALID_AMOUNT: u64 = 5;

    /// 常量
    const COLLATERAL_RATIO: u64 = 1500000; // 150%
    const RATIO_PRECISION: u64 = 1000000;
    const PRICE_PRECISION: u64 = 100000000; // 10^8

    /// 合成股票配置
    struct StockConfig has store {
        symbol: String,
        min_collateral_ratio: u64,
        is_active: bool,
    }

    /// 合成股票管理器
    struct StockManager has key {
        admin: address,
        oracle_addr: address,
        stocks: Table<String, StockConfig>,
        total_stocks_minted: Table<String, u64>, // symbol -> total_amount
    }

    /// 用户抵押品信息
    struct UserCollateral has key {
        usdt_deposited: u64,
        usdc_deposited: u64,
        stocks_minted: Table<String, u64>, // symbol -> amount
    }

    /// 事件结构
    #[event]
    struct StockMintedEvent has drop, store {
        user: address,
        symbol: String,
        amount: u64,
        collateral_used: u64,
        collateral_type: String,
    }

    #[event]
    struct StockBurnedEvent has drop, store {
        user: address,
        symbol: String,
        amount: u64,
        collateral_released: u64,
        collateral_type: String,
    }

    #[event]
    struct CollateralDepositedEvent has drop, store {
        user: address,
        amount: u64,
        collateral_type: String,
    }

    /// 初始化合成股票管理器
    public entry fun initialize(admin: &signer, oracle_addr: address) {
        let admin_addr = signer::address_of(admin);
        
        move_to(admin, StockManager {
            admin: admin_addr,
            oracle_addr,
            stocks: table::new(),
            total_stocks_minted: table::new(),
        });
    }

    /// 添加支持的合成股票
    public entry fun add_stock(
        admin: &signer,
        symbol: String,
        min_collateral_ratio: u64
    ) acquires StockManager {
        let admin_addr = signer::address_of(admin);
        let manager = borrow_global_mut<StockManager>(admin_addr);
        
        assert!(admin_addr == manager.admin, error::permission_denied(E_NOT_AUTHORIZED));
        
        let config = StockConfig {
            symbol,
            min_collateral_ratio,
            is_active: true,
        };
        
        table::add(&mut manager.stocks, symbol, config);
        table::add(&mut manager.total_stocks_minted, symbol, 0);
    }

    /// 存入 USDT 抵押品
    public entry fun deposit_usdt(user: &signer, amount: u64) acquires UserCollateral {
        let user_addr = signer::address_of(user);
        
        assert!(amount > 0, error::invalid_argument(E_INVALID_AMOUNT));
        
        if (!exists<UserCollateral>(user_addr)) {
            move_to(user, UserCollateral {
                usdt_deposited: 0,
                usdc_deposited: 0,
                stocks_minted: table::new(),
            });
        };
        
        let collateral = borrow_global_mut<UserCollateral>(user_addr);
        collateral.usdt_deposited = collateral.usdt_deposited + amount;

        event::emit(CollateralDepositedEvent {
            user: user_addr,
            amount,
            collateral_type: std::string::utf8(b"USDT"),
        });
    }

    /// 存入 USDC 抵押品
    public entry fun deposit_usdc(user: &signer, amount: u64) acquires UserCollateral {
        let user_addr = signer::address_of(user);
        
        assert!(amount > 0, error::invalid_argument(E_INVALID_AMOUNT));
        
        if (!exists<UserCollateral>(user_addr)) {
            move_to(user, UserCollateral {
                usdt_deposited: 0,
                usdc_deposited: 0,
                stocks_minted: table::new(),
            });
        };
        
        let collateral = borrow_global_mut<UserCollateral>(user_addr);
        collateral.usdc_deposited = collateral.usdc_deposited + amount;

        event::emit(CollateralDepositedEvent {
            user: user_addr,
            amount,
            collateral_type: std::string::utf8(b"USDC"),
        });
    }

    /// 铸造合成股票
    public entry fun mint_stock(
        user: &signer,
        admin_addr: address,
        symbol: String,
        amount: u64,
        use_usdt: bool
    ) acquires StockManager, UserCollateral {
        let user_addr = signer::address_of(user);
        let manager = borrow_global_mut<StockManager>(admin_addr);
        
        // 检查股票是否支持
        assert!(table::contains(&manager.stocks, symbol), error::not_found(E_STOCK_NOT_SUPPORTED));
        let stock_config = table::borrow(&manager.stocks, symbol);
        assert!(stock_config.is_active, error::invalid_state(E_STOCK_NOT_SUPPORTED));
        
        // 获取股票价格
        let (stock_price, _) = oracle::get_price(manager.oracle_addr, symbol);
        
        // 计算所需抵押品 (避免数学溢出)
        let value_in_usdt = (amount * stock_price) / PRICE_PRECISION;
        let required_collateral = (value_in_usdt * stock_config.min_collateral_ratio) / RATIO_PRECISION;
        
        // 检查用户抵押品
        assert!(exists<UserCollateral>(user_addr), error::invalid_state(E_INSUFFICIENT_COLLATERAL));
        let collateral = borrow_global_mut<UserCollateral>(user_addr);
        
        let available_collateral = if (use_usdt) {
            collateral.usdt_deposited
        } else {
            collateral.usdc_deposited
        };
        
        assert!(available_collateral >= required_collateral, error::invalid_argument(E_INSUFFICIENT_COLLATERAL));
        
        // 扣除抵押品
        if (use_usdt) {
            collateral.usdt_deposited = collateral.usdt_deposited - required_collateral;
        } else {
            collateral.usdc_deposited = collateral.usdc_deposited - required_collateral;
        };
        
        // 更新已铸造记录
        if (table::contains(&collateral.stocks_minted, symbol)) {
            let current_amount = *table::borrow(&collateral.stocks_minted, symbol);
            *table::borrow_mut(&mut collateral.stocks_minted, symbol) = current_amount + amount;
        } else {
            table::add(&mut collateral.stocks_minted, symbol, amount);
        };
        
        // 更新总铸造量
        let total_minted = table::borrow_mut(&mut manager.total_stocks_minted, symbol);
        *total_minted = *total_minted + amount;

        event::emit(StockMintedEvent {
            user: user_addr,
            symbol,
            amount,
            collateral_used: required_collateral,
            collateral_type: if (use_usdt) std::string::utf8(b"USDT") else std::string::utf8(b"USDC"),
        });
    }

    /// 销毁合成股票
    public entry fun burn_stock(
        user: &signer,
        admin_addr: address,
        symbol: String,
        amount: u64,
        release_to_usdt: bool
    ) acquires StockManager, UserCollateral {
        let user_addr = signer::address_of(user);
        let manager = borrow_global_mut<StockManager>(admin_addr);
        
        assert!(table::contains(&manager.stocks, symbol), error::not_found(E_STOCK_NOT_SUPPORTED));
        let stock_config = table::borrow(&manager.stocks, symbol);
        
        // 获取股票价格
        let (stock_price, _) = oracle::get_price(manager.oracle_addr, symbol);
        
        // 计算释放的抵押品 (避免数学溢出)
        let value_in_usdt = (amount * stock_price) / PRICE_PRECISION;
        let collateral_to_release = (value_in_usdt * stock_config.min_collateral_ratio) / RATIO_PRECISION;
        
        // 更新用户抵押品
        let collateral = borrow_global_mut<UserCollateral>(user_addr);
        
        // 检查用户是否有足够的股票
        assert!(table::contains(&collateral.stocks_minted, symbol), error::not_found(E_INSUFFICIENT_COLLATERAL));
        let user_minted = table::borrow_mut(&mut collateral.stocks_minted, symbol);
        assert!(*user_minted >= amount, error::invalid_argument(E_INSUFFICIENT_COLLATERAL));
        
        *user_minted = *user_minted - amount;
        
        if (release_to_usdt) {
            collateral.usdt_deposited = collateral.usdt_deposited + collateral_to_release;
        } else {
            collateral.usdc_deposited = collateral.usdc_deposited + collateral_to_release;
        };
        
        // 更新总铸造量
        let total_minted = table::borrow_mut(&mut manager.total_stocks_minted, symbol);
        *total_minted = *total_minted - amount;

        event::emit(StockBurnedEvent {
            user: user_addr,
            symbol,
            amount,
            collateral_released: collateral_to_release,
            collateral_type: if (release_to_usdt) std::string::utf8(b"USDT") else std::string::utf8(b"USDC"),
        });
    }

    // 视图函数
    #[view]
    public fun get_user_collateral(user: address): (u64, u64) acquires UserCollateral {
        if (!exists<UserCollateral>(user)) {
            return (0, 0)
        };
        
        let collateral = borrow_global<UserCollateral>(user);
        (collateral.usdt_deposited, collateral.usdc_deposited)
    }

    #[view]
    public fun get_user_minted_stocks(user: address, symbol: String): u64 acquires UserCollateral {
        if (!exists<UserCollateral>(user)) {
            return 0
        };
        
        let collateral = borrow_global<UserCollateral>(user);
        if (!table::contains(&collateral.stocks_minted, symbol)) {
            return 0
        };
        
        *table::borrow(&collateral.stocks_minted, symbol)
    }

    #[view]
    public fun calculate_required_collateral(
        admin_addr: address,
        symbol: String,
        amount: u64
    ): u64 acquires StockManager {
        let manager = borrow_global<StockManager>(admin_addr);
        let stock_config = table::borrow(&manager.stocks, symbol);
        let (stock_price, _) = oracle::get_price(manager.oracle_addr, symbol);
        
        let value_in_usdt = (amount * stock_price) / PRICE_PRECISION;
        (value_in_usdt * stock_config.min_collateral_ratio) / RATIO_PRECISION
    }

    #[view]
    public fun get_total_minted(admin_addr: address, symbol: String): u64 acquires StockManager {
        let manager = borrow_global<StockManager>(admin_addr);
        if (!table::contains(&manager.total_stocks_minted, symbol)) {
            return 0
        };
        *table::borrow(&manager.total_stocks_minted, symbol)
    }
}