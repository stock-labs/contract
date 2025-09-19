/// AptoStock Basic Tests - Simplified
/// 简化的基础功能测试
#[test_only]
module aptostock::basic_tests {
    use std::string;
    use std::signer;
    use aptos_framework::account;
    use aptos_framework::timestamp;
    use aptostock::oracle;
    use aptostock::synthetic_stock;

    // 测试辅助函数
    fun setup_test(): (signer, address) {
        // 初始化时间戳
        timestamp::set_time_has_started_for_testing(&account::create_signer_for_test(@0x1));
        
        let admin = account::create_signer_for_test(@0x1);
        let admin_addr = signer::address_of(&admin);
        (admin, admin_addr)
    }

    #[test]
    public fun test_oracle_initialization() {
        let (admin, admin_addr) = setup_test();
        
        // 初始化 Oracle
        oracle::initialize(&admin, 3600);
        
        // 验证 Oracle 已初始化
        assert!(oracle::get_oracle_admin(admin_addr) == admin_addr, 1);
        assert!(oracle::get_max_price_age(admin_addr) == 3600, 2);
    }

    #[test]
    public fun test_price_feed() {
        let (admin, admin_addr) = setup_test();
        
        // 初始化 Oracle
        oracle::initialize(&admin, 3600);
        
        // 授权管理员为价格喂价者
        oracle::authorize_feeder(&admin, admin_addr, true);
        
        // 检查授权状态
        assert!(oracle::is_authorized_feeder(admin_addr, admin_addr), 3);
        
        // 更新价格
        let symbol = string::utf8(b"AAPL");
        oracle::update_price(&admin, admin_addr, symbol, 15000000000, 9500);
        
        // 验证价格
        let (price, confidence) = oracle::get_price(admin_addr, symbol);
        assert!(price == 15000000000, 4);
        assert!(confidence == 9500, 5);
    }

    #[test]
    public fun test_synthetic_stock_basic() {
        let (admin, admin_addr) = setup_test();
        
        // 初始化系统
        oracle::initialize(&admin, 3600);
        synthetic_stock::initialize(&admin, admin_addr);
        oracle::authorize_feeder(&admin, admin_addr, true);
        
        // 添加股票和价格
        let symbol = string::utf8(b"AAPL");
        synthetic_stock::add_stock(&admin, symbol, 1500000);
        oracle::update_price(&admin, admin_addr, symbol, 15000000000, 9500);
        
        // 验证计算所需抵押品
        let required_collateral = synthetic_stock::calculate_required_collateral(
            admin_addr, symbol, 100000000 // 1 AAPL (scaled by 10^8)
        );
        
        // 验证抵押品计算正确
        assert!(required_collateral > 0, 6);
    }

    #[test]
    public fun test_collateral_operations() {
        let (admin, admin_addr) = setup_test();
        let user = account::create_signer_for_test(@0x2);
        let user_addr = signer::address_of(&user);
        
        // 初始化系统
        oracle::initialize(&admin, 3600);
        synthetic_stock::initialize(&admin, admin_addr);
        
        // 用户存入抵押品
        synthetic_stock::deposit_usdt(&user, 1000000000); // 1000 USDT
        synthetic_stock::deposit_usdc(&user, 500000000);  // 500 USDC
        
        // 验证抵押品余额
        let (usdt_balance, usdc_balance) = synthetic_stock::get_user_collateral(user_addr);
        assert!(usdt_balance == 1000000000, 7);
        assert!(usdc_balance == 500000000, 8);
    }

    #[test]
    public fun test_stock_mint_burn() {
        let (admin, admin_addr) = setup_test();
        let user = account::create_signer_for_test(@0x2);
        let user_addr = signer::address_of(&user);
        
        // 初始化系统
        oracle::initialize(&admin, 3600);
        synthetic_stock::initialize(&admin, admin_addr);
        oracle::authorize_feeder(&admin, admin_addr, true);
        
        // 设置股票和价格
        let symbol = string::utf8(b"AAPL");
        synthetic_stock::add_stock(&admin, symbol, 1500000);
        oracle::update_price(&admin, admin_addr, symbol, 15000000000, 9500); // $150
        
        // 用户存入抵押品
        synthetic_stock::deposit_usdt(&user, 30000000000); // 300 USDT
        
        // 铸造股票
        synthetic_stock::mint_stock(&user, admin_addr, symbol, 100000000, true); // 1 AAPL
        
        // 验证铸造记录
        let minted_amount = synthetic_stock::get_user_minted_stocks(user_addr, symbol);
        assert!(minted_amount == 100000000, 9);
        
        // 销毁股票
        synthetic_stock::burn_stock(&user, admin_addr, symbol, 50000000, true); // 0.5 AAPL
        
        // 验证销毁后余额
        let remaining_amount = synthetic_stock::get_user_minted_stocks(user_addr, symbol);
        assert!(remaining_amount == 50000000, 10);
    }

    #[test]
    public fun test_total_supply_tracking() {
        let (admin, admin_addr) = setup_test();
        let user1 = account::create_signer_for_test(@0x2);
        let user2 = account::create_signer_for_test(@0x3);
        
        // 初始化系统
        oracle::initialize(&admin, 3600);
        synthetic_stock::initialize(&admin, admin_addr);
        oracle::authorize_feeder(&admin, admin_addr, true);
        
        let symbol = string::utf8(b"TSLA");
        synthetic_stock::add_stock(&admin, symbol, 1500000);
        oracle::update_price(&admin, admin_addr, symbol, 25000000000, 9000); // $250
        
        // 两个用户存入抵押品和铸造股票
        synthetic_stock::deposit_usdt(&user1, 40000000000); // 400 USDT
        synthetic_stock::deposit_usdt(&user2, 40000000000); // 400 USDT
        
        synthetic_stock::mint_stock(&user1, admin_addr, symbol, 100000000, true); // 1 TSLA
        synthetic_stock::mint_stock(&user2, admin_addr, symbol, 50000000, true);  // 0.5 TSLA
        
        // 验证总铸造量
        let total_minted = synthetic_stock::get_total_minted(admin_addr, symbol);
        assert!(total_minted == 150000000, 11); // 1.5 TSLA total
    }
}