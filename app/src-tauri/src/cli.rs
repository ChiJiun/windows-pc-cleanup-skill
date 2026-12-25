//! 命令列模式，給不支援 MCP 的 agent 或腳本使用。結果一律以 JSON 輸出到 stdout。
//! 入口有兩個：主控台版 `pc-cleanup-cli.exe ...`（建議；shell 會等它結束並取得結束代碼），
//! 以及桌面版 `pc-cleanup.exe --cli ...`（release 是視窗程式，PowerShell 直接呼叫時不等待、拿不到結束代碼）。
//!
//! ```text
//! pc-cleanup.exe --cli list-tools [--lang en|zh-TW]
//! pc-cleanup.exe --cli <工具名> [--json '<JSON 物件>' | --json - | --json-file <檔案>] [--arg 鍵=值 ...]
//!                [--session <工作階段資料夾>|latest] [--lang en|zh-TW]
//! ```
//!
//! - 和 MCP、桌面版共用 tools::specs() 與 tools::run_tool()，新增的工具自動可用。
//! - 會改動電腦的動作（apply=true）一樣跳 Windows 確認視窗，沒有任何旗標可以略過。
//! - 每次執行是獨立的程序：需要沿用同一個工作階段（例如先 scan_cleanup_targets 再 clear_folder）時，
//!   用 --session 指定前一次輸出的 sessionDir。
//! - 結束代碼：0 成功；1 工具執行失敗；2 參數錯誤；3 使用者在確認視窗按了取消。

use crate::confirm::Origin;
use crate::tools::{self, Core};
use serde_json::{Map, Value, json};
use std::io::{Read, Write};
use std::path::{Path, PathBuf};

pub const EXIT_OK: i32 = 0;
pub const EXIT_FAILED: i32 = 1;
pub const EXIT_USAGE: i32 = 2;
pub const EXIT_CANCELLED: i32 = 3;

const USAGE: &str = "usage: pc-cleanup-cli.exe list-tools | pc-cleanup-cli.exe <tool> [--json '<object>' | --json - | --json-file <path>] [--arg key=value ...] [--session <dir>|latest] [--lang en|zh-TW]";

#[derive(Debug, Default, PartialEq)]
pub(crate) struct Parsed {
    pub command: String,
    pub json: Option<String>,
    pub json_file: Option<PathBuf>,
    pub args: Vec<(String, String)>,
    pub session: Option<String>,
}

/// 解析 --cli 之後的參數（--lang 由呼叫端先處理，這裡略過）
pub(crate) fn parse(argv: &[String]) -> Result<Parsed, String> {
    let mut p = Parsed::default();
    let mut it = argv.iter();
    while let Some(a) = it.next() {
        let mut value = |flag: &str| it.next().cloned().ok_or_else(|| format!("{flag} needs a value"));
        match a.as_str() {
            "--json" => {
                if p.json.is_some() || p.json_file.is_some() {
                    return Err("use only one of --json / --json-file".into());
                }
                p.json = Some(value("--json")?);
            }
            "--json-file" => {
                if p.json.is_some() || p.json_file.is_some() {
                    return Err("use only one of --json / --json-file".into());
                }
                p.json_file = Some(PathBuf::from(value("--json-file")?));
            }
            "--arg" => {
                let kv = value("--arg")?;
                let (k, v) = kv.split_once('=').ok_or_else(|| format!("--arg must be key=value: {kv}"))?;
                if k.is_empty() {
                    return Err(format!("--arg must be key=value: {kv}"));
                }
                p.args.push((k.to_string(), v.to_string()));
            }
            "--session" => p.session = Some(value("--session")?),
            "--lang" => {
                value("--lang")?;
            }
            s if s.starts_with("--") => return Err(format!("unknown option: {s}")),
            s if p.command.is_empty() => p.command = s.to_string(),
            s => return Err(format!("unexpected argument: {s}")),
        }
    }
    if p.command.is_empty() {
        return Err("missing command".into());
    }
    Ok(p)
}

/// 組出工具參數：先讀 --json／--json-file（必須是 JSON 物件），再用 --arg 覆蓋。
/// --arg 的值能解析成 JSON 就用 JSON（true、5、["a"]），否則當字串（例如 Windows 路徑）。
pub(crate) fn build_args(p: &Parsed, stdin: &mut dyn Read) -> Result<Value, String> {
    let text = match (&p.json, &p.json_file) {
        (Some(j), _) if j == "-" => {
            let mut s = String::new();
            stdin.read_to_string(&mut s).map_err(|e| format!("cannot read stdin: {e}"))?;
            Some(s)
        }
        (Some(j), _) => Some(j.clone()),
        // 開啟前先確認：相對路徑以目前資料夾補成完整路徑後，必須在本機磁碟區上、存在、路徑上沒有連結
        // （UNC、\\?\、網路磁碟機、經由連結的路徑可能經 SMB 連到外部主機，一律不開啟）
        (None, Some(f)) if !json_file_ok(f) => return Err(format!("--json-file must be an existing file on a local drive, not UNC, \\\\?\\ forms, a network drive or a path through a link: {}", f.display())),
        (None, Some(f)) => Some(std::fs::read_to_string(f).map_err(|e| format!("cannot read {}: {e}", f.display()))?),
        (None, None) => None,
    };
    let mut obj = match text.as_deref().map(|t| t.trim_start_matches('\u{feff}').trim()) {
        None | Some("") => Map::new(),
        Some(t) => match serde_json::from_str::<Value>(t) {
            Ok(Value::Object(m)) => m,
            Ok(_) => return Err("tool arguments must be a JSON object".into()),
            Err(e) => return Err(format!("invalid JSON in tool arguments: {e}")),
        },
    };
    for (k, v) in &p.args {
        let val = serde_json::from_str::<Value>(v).unwrap_or_else(|_| Value::String(v.clone()));
        obj.insert(k.clone(), val);
    }
    Ok(Value::Object(obj))
}

/// UNC（\\主機、//主機）、\\?\、\\.\、\??\ 開頭的路徑。只看字串
fn is_unc_like(s: &str) -> bool {
    let t = s.trim_start().replace('/', "\\");
    t.starts_with("\\\\") || t.starts_with("\\??\\")
}

/// --json-file：UNC 類的形式直接拒絕；其他以目前資料夾補成完整路徑後交給 tools::local_path_exists
/// （本機磁碟區、逐段不跟進連結）。目前資料夾本身是 UNC 時，相對路徑也會被拒
fn json_file_ok(f: &Path) -> bool {
    let s = f.to_string_lossy();
    if is_unc_like(&s) {
        return false;
    }
    let full = if tools::is_drive_abs(&s) {
        s.replace('/', "\\")
    } else if s.starts_with(['\\', '/']) || s.get(1..2) == Some(":") {
        return false; // \x（目前磁碟的根目錄）與 C:x（磁碟代號後接相對路徑）不接受，避免依賴各磁碟的目前資料夾
    } else {
        match std::env::current_dir() {
            Ok(d) => d.join(s.replace('/', "\\").as_str()).to_string_lossy().into_owned(),
            Err(_) => return false,
        }
    };
    tools::local_path_exists(&full)
}

/// --session：只接受工作階段根資料夾底下、已有 baseline.json 的資料夾；latest 代表最新的一個
pub(crate) fn resolve_session(spec: &str, root: &Path) -> Result<PathBuf, String> {
    // 指定路徑時，先只用字串確認是磁碟路徑、在工作階段根資料夾底下，才開啟（UNC 等外部路徑不會被存取）
    if !spec.eq_ignore_ascii_case("latest") {
        let croot0 = tools::canonical(root);
        let mut dirs: Vec<&Path> = vec![root];
        if let Some(c) = &croot0 {
            dirs.push(c);
        }
        if !tools::is_drive_abs(spec) || !tools::string_inside_any(spec, &dirs, false) {
            return Err(format!("not a session folder inside {}: {spec}", root.display()));
        }
    }
    let croot = tools::canonical(root).ok_or_else(|| format!("sessions folder not found: {}", root.display()))?;
    let dir = if spec.eq_ignore_ascii_case("latest") {
        let mut found: Vec<PathBuf> = std::fs::read_dir(&croot)
            .map_err(|e| format!("{}: {e}", croot.display()))?
            .flatten()
            .map(|e| e.path())
            .filter(|p| p.join("baseline.json").is_file())
            .collect();
        // 資料夾名稱是 yyyyMMdd-HHmmss，依名稱排序就是依時間排序
        found.sort();
        found.pop().ok_or("no session found; run start_session first")?
    } else {
        PathBuf::from(spec)
    };
    let c = tools::canonical(&dir).ok_or_else(|| format!("session folder not found: {spec}"))?;
    if !tools::is_inside(&c, &croot) || !c.is_dir() || !c.join("baseline.json").is_file() {
        return Err(format!("not a session folder inside {}: {spec}", croot.display()));
    }
    Ok(c)
}

fn list_tools(core: &Core) -> Value {
    let lang = core.lang();
    let tools: Vec<Value> = tools::specs()
        .iter()
        .map(|t| json!({ "name": t.name, "description": t.description(&lang), "mutating": crate::mcp::is_mutating(&t.schema), "inputSchema": t.schema }))
        .collect();
    json!({ "ok": true, "tools": tools })
}

fn usage_error(e: &str) -> (Value, i32) {
    (json!({ "ok": false, "error": e, "usage": USAGE }), EXIT_USAGE)
}

/// 執行 CLI，回傳要輸出的 JSON 與結束代碼（方便測試，不直接碰 stdout）
pub(crate) fn execute(core: &Core, argv: &[String], stdin: &mut dyn Read) -> (Value, i32) {
    let p = match parse(argv) {
        Ok(p) => p,
        Err(e) => return usage_error(&e),
    };
    match p.command.as_str() {
        "list-tools" => return (list_tools(core), EXIT_OK),
        "help" | "--help" => return (json!({ "ok": true, "usage": USAGE }), EXIT_OK),
        _ => {}
    }
    let name = p.command.as_str();
    if !tools::specs().iter().any(|t| t.name == name) {
        return usage_error(&format!("unknown tool: {name} (run --cli list-tools)"));
    }
    let args = match build_args(&p, stdin) {
        Ok(a) => a,
        Err(e) => return usage_error(&e),
    };
    if let Some(spec) = &p.session {
        match resolve_session(spec, &tools::sessions_root()) {
            Ok(dir) => match core.session.lock() {
                Ok(mut s) => *s = Some(dir),
                Err(e) => return (json!({ "ok": false, "tool": name, "error": e.to_string() }), EXIT_FAILED),
            },
            Err(e) => return usage_error(&e),
        }
    }
    let r = tools::run_tool(core, name, &args, &Origin::Cli);
    let session = core.session.lock().ok().and_then(|s| s.clone());
    match r {
        Ok(r) => {
            let code = if r.cancelled {
                EXIT_CANCELLED
            } else if r.ok {
                EXIT_OK
            } else {
                EXIT_FAILED
            };
            (json!({ "ok": r.ok, "tool": name, "cancelled": r.cancelled, "exitCode": r.exit_code, "errorLines": r.error_lines, "output": r.output, "data": r.data, "sessionDir": session }), code)
        }
        Err(e) => (json!({ "ok": false, "tool": name, "cancelled": false, "error": e, "sessionDir": session }), EXIT_FAILED),
    }
}

/// release 版是 Windows 視窗程式（沒有主控台）：從終端機直接執行、沒有導向 stdout 時，附加到上層的主控台才看得到輸出。
/// 被 agent 以管線呼叫時 stdout 已經是管線，不做任何事。
fn attach_parent_console() {
    use windows_sys::Win32::System::Console::{ATTACH_PARENT_PROCESS, AttachConsole, GetStdHandle, STD_OUTPUT_HANDLE};
    // SAFETY：只查詢與附加主控台，沒有傳入指標
    unsafe {
        let h = GetStdHandle(STD_OUTPUT_HANDLE);
        if h.is_null() || h == windows_sys::Win32::Foundation::INVALID_HANDLE_VALUE {
            AttachConsole(ATTACH_PARENT_PROCESS);
        }
    }
}

fn print(out: &Value) {
    let text = serde_json::to_string_pretty(out).unwrap_or_else(|_| "{\"ok\":false}".into());
    let mut stdout = std::io::stdout();
    let _ = writeln!(stdout, "{text}").and_then(|_| stdout.flush());
}

pub fn run(core: &Core, argv: &[String]) -> i32 {
    attach_parent_console();
    let (out, code) = execute(core, argv, &mut std::io::stdin());
    print(&out);
    code
}

pub fn print_usage_error(message: &str) -> i32 {
    attach_parent_console();
    let (out, code) = usage_error(message);
    print(&out);
    code
}

#[cfg(test)]
mod tests {
    use super::*;

    fn v(a: &[&str]) -> Vec<String> {
        a.iter().map(|s| s.to_string()).collect()
    }

    #[test]
    fn parses_options() {
        let p = parse(&v(&["scan_overview", "--json", r#"{"top":3}"#, "--arg", "x=1", "--session", "latest", "--lang", "en"])).unwrap();
        assert_eq!(p.command, "scan_overview");
        assert_eq!(p.json.as_deref(), Some(r#"{"top":3}"#));
        assert_eq!(p.args, vec![("x".to_string(), "1".to_string())]);
        assert_eq!(p.session.as_deref(), Some("latest"));
        assert!(parse(&v(&[])).is_err());
        assert!(parse(&v(&["a", "b"])).is_err());
        assert!(parse(&v(&["a", "--json"])).is_err());
        assert!(parse(&v(&["a", "--json", "{}", "--json-file", "x"])).is_err());
        assert!(parse(&v(&["a", "--arg", "noequals"])).is_err());
        assert!(parse(&v(&["a", "--yes"])).is_err());
    }

    #[test]
    fn builds_arguments_from_json_stdin_and_pairs() {
        let p = parse(&v(&["t", "--json", r#"{"top":3,"apply":false}"#, "--arg", "apply=true", "--arg", r"path=C:\Temp\x"])).unwrap();
        let a = build_args(&p, &mut std::io::empty()).unwrap();
        assert_eq!(a, json!({ "top": 3, "apply": true, "path": r"C:\Temp\x" }));
        let p = parse(&v(&["t", "--json", "-"])).unwrap();
        let a = build_args(&p, &mut "\u{feff}{\"roots\":[\"D:\\\\\"]}".as_bytes()).unwrap();
        assert_eq!(a, json!({ "roots": ["D:\\"] }));
        let p = parse(&v(&["t", "--json", "[1]"])).unwrap();
        assert!(build_args(&p, &mut std::io::empty()).is_err());
        let p = parse(&v(&["t", "--json", "{bad"])).unwrap();
        assert!(build_args(&p, &mut std::io::empty()).is_err());
    }

    #[test]
    fn usage_errors_exit_2_and_list_tools_marks_mutating() {
        let core = Core::new();
        let (out, code) = execute(&core, &v(&["no_such_tool"]), &mut std::io::empty());
        assert_eq!(code, EXIT_USAGE);
        assert_eq!(out["ok"], false);
        let (out, code) = execute(&core, &v(&["list-tools"]), &mut std::io::empty());
        assert_eq!(code, EXIT_OK);
        let tools = out["tools"].as_array().unwrap();
        assert_eq!(tools.len(), tools::specs().len());
        let get = |n: &str| tools.iter().find(|t| t["name"] == n).unwrap();
        assert_eq!(get("clear_folder")["mutating"], true);
        assert_eq!(get("scan_overview")["mutating"], false);
    }

    #[test]
    fn session_must_be_inside_sessions_root() {
        let base = std::env::temp_dir().join(format!("pcc-cli-test-{}", std::process::id()));
        let root = base.join("PCCleanup");
        let old = root.join("20250101-000000");
        let new = root.join("20250102-000000");
        let outside = base.join("elsewhere");
        for d in [&old, &new, &outside] {
            std::fs::create_dir_all(d).unwrap();
            std::fs::write(d.join("baseline.json"), "{}").unwrap();
        }
        std::fs::create_dir_all(root.join("20250103-000000")).unwrap(); // 沒有 baseline.json，不算
        assert!(resolve_session("latest", &root).unwrap().ends_with("20250102-000000"));
        assert!(resolve_session(&old.to_string_lossy(), &root).is_ok());
        assert!(resolve_session(&outside.to_string_lossy(), &root).is_err());
        assert!(resolve_session(&root.join("20250103-000000").to_string_lossy(), &root).is_err());
        assert!(resolve_session(&root.join(r"20250102-000000\..\..\elsewhere").to_string_lossy(), &root).is_err());
        // UNC 與 \\?\ 形式在開啟前就拒絕（不會等網路逾時）
        for spec in [r"\\127.0.0.1\nosuchshare\20250101-000000", r"\\?\UNC\127.0.0.1\nosuchshare\x", r"\\.\C:\x", "//127.0.0.1/nosuchshare/x"] {
            let t = std::time::Instant::now();
            assert!(resolve_session(spec, &root).is_err(), "{spec}");
            assert!(t.elapsed() < std::time::Duration::from_millis(500), "{spec}");
        }
        let _ = std::fs::remove_dir_all(&base);
    }
}

#[cfg(test)]
mod precheck_tests {
    use super::*;

    #[test]
    fn json_file_rejects_unc_like_paths_before_opening() {
        for f in [r"\\127.0.0.1\nosuchshare\args.json", r"\\?\UNC\127.0.0.1\s\a.json", r"\\.\C:\a.json", r"\??\C:\a.json", "//127.0.0.1/s/a.json"] {
            let p = Parsed { command: "scan_overview".into(), json_file: Some(PathBuf::from(f)), ..Default::default() };
            let t = std::time::Instant::now();
            let e = build_args(&p, &mut std::io::empty()).unwrap_err();
            assert!(e.contains("local drive"), "{f}: {e}");
            assert!(t.elapsed() < std::time::Duration::from_millis(500), "{f}");
        }
        assert!(!is_unc_like(r"C:\x\args.json") && !is_unc_like("args.json") && !is_unc_like(r"sub\args.json"));
        // 本機磁碟上存在的檔案可以讀；不存在的、經由 junction 的、\x 與 C:x 形式都拒絕
        let base = std::env::temp_dir().join(format!("pcc-jsonfile-{}", std::process::id()));
        std::fs::create_dir_all(&base).unwrap();
        let f = base.join("args.json");
        std::fs::write(&f, r#"{"a":1}"#).unwrap();
        let link = base.join("link");
        let st = std::process::Command::new("cmd").args(["/c", "mklink", "/J"]).arg(&link).arg(&base).output().unwrap();
        assert!(st.status.success(), "mklink /J failed");
        assert!(json_file_ok(&f), "{}", f.display());
        assert!(!json_file_ok(&base.join("missing.json")));
        assert!(!json_file_ok(&link.join("args.json")), "經由 junction");
        assert!(!json_file_ok(Path::new(r"\args.json")) && !json_file_ok(Path::new("C:args.json")));
        let _ = std::fs::remove_dir(&link);
        let _ = std::fs::remove_dir_all(&base);
    }
}
