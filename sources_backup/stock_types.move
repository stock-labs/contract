/// AptoStock Stock Types
/// 定义各种合成股票代币类型
module aptostock::stock_types {
    use std::string;

    /// Apple Inc. (AAPL) 合成股票
    struct AAPL has key, store {}

    /// Tesla Inc. (TSLA) 合成股票  
    struct TSLA has key, store {}

    /// Microsoft Corp. (MSFT) 合成股票
    struct MSFT has key, store {}

    /// Amazon.com Inc. (AMZN) 合成股票
    struct AMZN has key, store {}

    /// Alphabet Inc. (GOOGL) 合成股票
    struct GOOGL has key, store {}

    /// Meta Platforms Inc. (META) 合成股票
    struct META has key, store {}

    /// NVIDIA Corp. (NVDA) 合成股票
    struct NVDA has key, store {}

    /// Netflix Inc. (NFLX) 合成股票
    struct NFLX has key, store {}

    /// Robinhood Markets Inc. (HOOD) 合成股票
    struct HOOD has key, store {}

    /// GameStop Corp. (GME) 合成股票
    struct GME has key, store {}

    /// 稳定币类型
    struct USDT has key, store {}
    struct USDC has key, store {}

    /// 获取股票符号
    public fun get_symbol<StockType>(): string::String {
        // 这里应该使用 type_info 来获取实际类型名称
        // 简化处理，返回空字符串
        string::utf8(b"")
    }

    /// 获取股票名称
    public fun get_name<StockType>(): string::String {
        // 简化处理，返回空字符串
        string::utf8(b"")
    }

    /// 获取股票小数位数
    public fun get_decimals<StockType>(): u8 {
        8 // 默认 8 位小数
    }
}