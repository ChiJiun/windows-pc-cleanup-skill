//! pc-cleanup-cli.exe：命令列模式的主控台版（console 子系統）。
//! 和 `pc-cleanup.exe --cli` 共用 cli.rs，但 shell 會等它結束並取得 stdout 與結束代碼，
//! 給不支援 MCP 的 agent 與腳本使用。第一個參數可以省略 --cli。

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let args = if args.first().is_some_and(|a| a == "--cli") { &args[1..] } else { &args[..] };
    std::process::exit(pc_cleanup_lib::run_cli(args));
}
