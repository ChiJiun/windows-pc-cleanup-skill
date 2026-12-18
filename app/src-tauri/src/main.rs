// release 版不要多開一個主控台視窗（不能拿掉）
#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    if let Some(pos) = args.iter().position(|a| a == "--cli") {
        // pc-cleanup.exe --cli ...：命令列模式，輸出 JSON，不開視窗。
        // release 版是視窗程式，PowerShell 直接呼叫時拿不到結束代碼，agent 請改用主控台版 pc-cleanup-cli.exe。
        // --cli 不是第一個參數時不要誤開桌面版，回參數錯誤。
        let code = if pos == 0 { pc_cleanup_lib::run_cli(&args[1..]) } else { pc_cleanup_lib::cli_usage_error("--cli must be the first argument") };
        std::process::exit(code);
    } else if args.iter().any(|a| a == "--mcp") {
        // pc-cleanup.exe --mcp：以 stdio MCP server 模式執行，不開視窗
        pc_cleanup_lib::run_mcp(&args);
    } else {
        pc_cleanup_lib::run();
    }
}
