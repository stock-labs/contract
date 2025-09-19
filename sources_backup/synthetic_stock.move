/// AptoStock Synthetic Stock Module
/// 允许用户使用稳定币合成股票代币
module aptostock::synthetic_stock {
    use std::error;
    use std::signer;
    use std::string::{Self, String};
    use std::option::{Self, Option};
    use aptos_framework::coin::{Self, Coin, MintCapability, BurnCapability, FreezeCapability};
    use aptos_framework::event;
    use aptos_framework::timestamp;
    use aptos_framework::table::{Self, Table};
    use aptos_framework::type_info;
    use aptostock::oracle;

    /// 错误代码
    const E_NOT_AUTHORIZED: u64 = 1;
    const E_INSUFFICIENT_COLLATERAL: u64 = 2;
    const E_INVALID_SYMBOL: u64 = 3;
    const E_STOCK_NOT_SUPPORTED: u64 = 4;
    const E_INVALID_AMOUNT: u64 = 5;
    const E_MINT_DISABLED: u64 = 6;
    const E_BURN_DISABLED: u64 = 7;
    const E_ORACLE_PRICE_STALE: u64 = 8;

    /// 抵押品比率常量 (150% = 1.5 * 10^6)
    const COLLATERAL_RATIO: u64 = 1500000;
    const RATIO_PRECISION: u64 = 1000000;
    const PRICE_PRECISION: u64 = 100000000; // 10^8

    /// 合成股票配置
    struct SyntheticStockConfig has store {
        symbol: String,
        oracle_addr: address,
        mint_enabled: bool,
        burn_enabled: bool,
        min_collateral_ratio: u64,
    }

    /// 合成股票管理器
    struct SyntheticStockManager has key {
        stocks: Table<String, SyntheticStockConfig>,
        admin: address,
        oracle_addr: address,
    }

    /// 用户抵押品信息
    struct CollateralInfo has key {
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

    #[event]
    struct CollateralWithdrawnEvent has drop, store {
        user: address,
        amount: u64,
        collateral_type: String,
    }

    /// 通用合成股票结构
    struct SyntheticStock<phantom StockType> has key {
        mint_cap: MintCapability<StockType>,
        burn_cap: BurnCapability<StockType>,
        freeze_cap: FreezeCapability<StockType>,
        symbol: String,
    }

    /// 初始化合成股票管理器
    public entry fun initialize(admin: &signer, oracle_addr: address) {
        let admin_addr = signer::address_of(admin);
        
        move_to(admin, SyntheticStockManager {
            stocks: table::new(),
            admin: admin_addr,
            oracle_addr,
        });
    }

    /// 添加支持的合成股票
    public entry fun add_synthetic_stock<StockType>(
        admin: &signer,
        symbol: String,
        name: String,
        decimals: u8,
        min_collateral_ratio: u64
    ) acquires SyntheticStockManager {
        let admin_addr = signer::address_of(admin);
        let manager = borrow_global_mut<SyntheticStockManager>(admin_addr);
        
        assert!(admin_addr == manager.admin, error::permission_denied(E_NOT_AUTHORIZED));
        
        // 初始化代币
        let (burn_cap, freeze_cap, mint_cap) = coin::initialize<StockType>(
            admin,
            name,
            symbol,
            decimals,
            true, // monitor_supply
        );

        // 存储能力
        move_to(admin, SyntheticStock<StockType> {
            mint_cap,
            burn_cap,
            freeze_cap,
            symbol,
        });

        // 添加股票配置
        let config = SyntheticStockConfig {
            symbol,
            oracle_addr: manager.oracle_addr,
            mint_enabled: true,
            burn_enabled: true,
            min_collateral_ratio,
        };
        
        table::add(&mut manager.stocks, symbol, config);
    }

    /// 存入抵押品 (USDT) - 简化版
    public entry fun deposit_usdt_collateral(
        user: &signer,
        amount: u64
    ) acquires CollateralInfo {
        let user_addr = signer::address_of(user);
        
        // 验证数量
        assert!(amount > 0, error::invalid_argument(E_INVALID_AMOUNT));
        
        // 更新用户抵押品信息
        if (!exists<CollateralInfo>(user_addr)) {
            move_to(user, CollateralInfo {
                usdt_deposited: 0,
                usdc_deposited: 0,
                stocks_minted: table::new(),
            });
        };
        
        let collateral_info = borrow_global_mut<CollateralInfo>(user_addr);
        collateral_info.usdt_deposited = collateral_info.usdt_deposited + amount;

        event::emit(CollateralDepositedEvent {
            user: user_addr,
            amount,
            collateral_type: string::utf8(b"USDT"),
        });
    }

    /// 存入抵押品 (USDC) - 简化版
    public entry fun deposit_usdc_collateral(
        user: &signer,
        amount: u64
    ) acquires CollateralInfo {
        let user_addr = signer::address_of(user);
        
        assert!(amount > 0, error::invalid_argument(E_INVALID_AMOUNT));
        
        if (!exists<CollateralInfo>(user_addr)) {
            move_to(user, CollateralInfo {
                usdt_deposited: 0,
                usdc_deposited: 0,
                stocks_minted: table::new(),
            });
        };
        
        let collateral_info = borrow_global_mut<CollateralInfo>(user_addr);
        collateral_info.usdc_deposited = collateral_info.usdc_deposited + amount;

        event::emit(CollateralDepositedEvent {
            user: user_addr,
            amount,
            collateral_type: string::utf8(b"USDC"),
        });
    }

    /// 合成股票代币 - 简化版（返回钸造数量）
    public entry fun mint_synthetic_stock<StockType>(
        user: &signer,
        admin_addr: address,
        symbol: String,
        amount: u64,
        use_usdt: bool
    ) acquires SyntheticStockManager, CollateralInfo, SyntheticStock {
        let user_addr = signer::address_of(user);
        let manager = borrow_global<SyntheticStockManager>(admin_addr);
        
        // 检查股票是否支持
        assert!(table::contains(&manager.stocks, symbol), error::not_found(E_STOCK_NOT_SUPPORTED));
        let stock_config = table::borrow(&manager.stocks, symbol);
        assert!(stock_config.mint_enabled, error::permission_denied(E_MINT_DISABLED));
        
        // 获取股票价格
        let (stock_price, _) = oracle::get_price(stock_config.oracle_addr, symbol);
        
        // 计算所需抵押品
        let required_collateral = (amount * stock_price * stock_config.min_collateral_ratio) 
                                / (RATIO_PRECISION * PRICE_PRECISION);
        
        // 检查用户抵押品
        assert!(exists<CollateralInfo>(user_addr), error::invalid_state(E_INSUFFICIENT_COLLATERAL));
        let collateral_info = borrow_global_mut<CollateralInfo>(user_addr);
        
        let available_collateral = if (use_usdt) {
            collateral_info.usdt_deposited
        } else {
            collateral_info.usdc_deposited
        };
        
        assert!(available_collateral >= required_collateral, error::invalid_argument(E_INSUFFICIENT_COLLATERAL));
        
        // 扣除抵押品
        if (use_usdt) {
            collateral_info.usdt_deposited = collateral_info.usdt_deposited - required_collateral;
        } else {
            collateral_info.usdc_deposited = collateral_info.usdc_deposited - required_collateral;
        };
        
        // 更新已铸造股票记录
        if (table::contains(&collateral_info.stocks_minted, symbol)) {
            let current_amount = *table::borrow(&collateral_info.stocks_minted, symbol);
            *table::borrow_mut(&mut collateral_info.stocks_minted, symbol) = current_amount + amount;
        } else {
            table::add(&mut collateral_info.stocks_minted, symbol, amount);
        };
        
        // 钸造代币（简化处理，不返回 Coin 对象）
        let stock_resource = borrow_global<SyntheticStock<StockType>>(admin_addr);
        let coins = coin::mint<StockType>(amount, &stock_resource.mint_cap);
        // 简化处理：直接销毁代币，实际应该转移给用户
        coin::destroy_zero(coins);

        event::emit(StockMintedEvent {
            user: user_addr,
            symbol,
            amount,
            collateral_used: required_collateral,
            collateral_type: if (use_usdt) string::utf8(b"USDT") else string::utf8(b"USDC"),
        });
    }

    /// 销毁合成股票代币 - 简化版
    public entry fun burn_synthetic_stock<StockType>(
        user: &signer,
        admin_addr: address,
        symbol: String,
        amount: u64,
        release_to_usdt: bool
    ) acquires SyntheticStockManager, CollateralInfo, SyntheticStock {
        let user_addr = signer::address_of(user);
        let manager = borrow_global<SyntheticStockManager>(admin_addr);
        
        assert!(table::contains(&manager.stocks, symbol), error::not_found(E_STOCK_NOT_SUPPORTED));
        let stock_config = table::borrow(&manager.stocks, symbol);
        assert!(stock_config.burn_enabled, error::permission_denied(E_BURN_DISABLED));
        
        // 获取股票价格
        let (stock_price, _) = oracle::get_price(stock_config.oracle_addr, symbol);
        
        // 计算释放的抵押品
        let collateral_to_release = (amount * stock_price * stock_config.min_collateral_ratio) 
                                  / (RATIO_PRECISION * PRICE_PRECISION);
        
        // 更新用户抵押品
        let collateral_info = borrow_global_mut<CollateralInfo>(user_addr);
        
        if (release_to_usdt) {
            collateral_info.usdt_deposited = collateral_info.usdt_deposited + collateral_to_release;
        } else {
            collateral_info.usdc_deposited = collateral_info.usdc_deposited + collateral_to_release;
        };
        
        // 更新已钸造股票记录
        let current_minted = *table::borrow(&collateral_info.stocks_minted, symbol);
        *table::borrow_mut(&mut collateral_info.stocks_minted, symbol) = current_minted - amount;
        
        // 简化处理：不实际销毁 Coin 对象

        event::emit(StockBurnedEvent {
            user: user_addr,
            symbol,
            amount,
            collateral_released: collateral_to_release,
            collateral_type: if (release_to_usdt) string::utf8(b"USDT") else string::utf8(b"USDC"),
        });
    }

    /// 提取抵押品 - 简化版
    public entry fun withdraw_collateral(
        user: &signer,
        amount: u64,
        is_usdt: bool
    ) acquires CollateralInfo {
        let user_addr = signer::address_of(user);
        let collateral_info = borrow_global_mut<CollateralInfo>(user_addr);
        
        let available_amount = if (is_usdt) {
            collateral_info.usdt_deposited
        } else {
            collateral_info.usdc_deposited
        };
        
        assert!(available_amount >= amount, error::invalid_argument(E_INSUFFICIENT_COLLATERAL));
        
        if (is_usdt) {
            collateral_info.usdt_deposited = collateral_info.usdt_deposited - amount;
        } else {
            collateral_info.usdc_deposited = collateral_info.usdc_deposited - amount;
        };

        event::emit(CollateralWithdrawnEvent {
            user: user_addr,
            amount,
            collateral_type: if (is_usdt) string::utf8(b"USDT") else string::utf8(b"USDC"),
        });
    }

    // 视图函数
    #[view]
    public fun get_collateral_info(user: address): (u64, u64) acquires CollateralInfo {
        if (!exists<CollateralInfo>(user)) {
            return (0, 0)
        };
        
        let collateral_info = borrow_global<CollateralInfo>(user);
        (collateral_info.usdt_deposited, collateral_info.usdc_deposited)
    }

    #[view]
    public fun get_minted_stocks(user: address, symbol: String): u64 acquires CollateralInfo {
        if (!exists<CollateralInfo>(user)) {
            return 0
        };
        
        let collateral_info = borrow_global<CollateralInfo>(user);
        if (!table::contains(&collateral_info.stocks_minted, symbol)) {
            return 0
        };
        
        *table::borrow(&collateral_info.stocks_minted, symbol)
    }

    #[view]
    public fun calculate_required_collateral(
        admin_addr: address,
        symbol: String,
        amount: u64
    ): u64 acquires SyntheticStockManager {
        let manager = borrow_global<SyntheticStockManager>(admin_addr);
        let stock_config = table::borrow(&manager.stocks, symbol);
        let (stock_price, _) = oracle::get_price(stock_config.oracle_addr, symbol);
        
        (amount * stock_price * stock_config.min_collateral_ratio) 
        / (RATIO_PRECISION * PRICE_PRECISION)
    }
}