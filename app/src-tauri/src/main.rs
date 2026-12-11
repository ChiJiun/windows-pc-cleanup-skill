// release 版不要多開一個主控台視窗（不能拿掉）
#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    if args.first().is_some_and(|a| a == "--cli") {
        // pc-cleanup.exe --cli ...：命令列模式，輸出 JSON，不開視窗
        std::process::exit(pc_cleanup_lib::run_cli(&args[1..]));
    } else if args.iter().any(|a| a == "--mcp") {
        // pc-cleanup.exe --mcp：以 stdio MCP server 模式執行，不開視窗
        pc_cleanup_lib::run_mcp(&args);
    } else {
        pc_cleanup_lib::run();
    }
}
