//! 整合測試：實際啟動 pc-cleanup.exe 的 --mcp 與 --cli 模式，確認 agent 能連上。
//! 只呼叫唯讀工具，不會改動電腦；工作階段資料夾導到暫存資料夾。

use serde_json::{Value, json};
use std::io::{BufRead, BufReader, Write};
use std::process::{Child, ChildStdin, Command, Stdio};
use std::sync::mpsc::{self, Receiver};
use std::time::{Duration, Instant};

const EXE: &str = env!("CARGO_BIN_EXE_pc-cleanup");
const CLI_EXE: &str = env!("CARGO_BIN_EXE_pc-cleanup-cli");
/// 等一次回應的上限。只用來避免卡住時永遠等下去；電腦忙碌時光啟動 PowerShell 就可能要十幾秒，
/// 會建立工作階段的呼叫要啟動兩次，所以留得寬一點（正常時不會等到這麼久）
const TIMEOUT: Duration = Duration::from_secs(180);

/// 工作階段根資料夾指到暫存路徑（多數測試用到的工具不建立工作階段，資料夾不必存在；會建立工作階段的測試自己移除它）
fn temp_sessions() -> std::path::PathBuf {
    std::env::temp_dir().join(format!("pcc-agent-test-{}", std::process::id()))
}

struct Mcp {
    child: Child,
    stdin: Option<ChildStdin>,
    lines: Receiver<String>,
}

impl Mcp {
    fn start() -> Self {
        Self::start_in(&temp_sessions())
    }

    fn start_in(sessions: &std::path::Path) -> Self {
        let mut child = Command::new(EXE)
            .args(["--mcp", "--lang", "en"])
            .env("PCC_SESSIONS_ROOT", sessions)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .expect("start pc-cleanup --mcp");
        let stdin = child.stdin.take();
        let stdout = child.stdout.take().unwrap();
        let (tx, rx) = mpsc::channel();
        std::thread::spawn(move || {
            for l in BufReader::new(stdout).lines() {
                let Ok(l) = l else { break };
                if tx.send(l).is_err() {
                    break;
                }
            }
        });
        Mcp { child, stdin, lines: rx }
    }

    fn send(&mut self, v: Value) {
        let s = self.stdin.as_mut().unwrap();
        writeln!(s, "{v}").unwrap();
        s.flush().unwrap();
    }

    /// 讀下一行；每一行都必須是 JSON-RPC 2.0 訊息（stdout 不能混入其他輸出）
    fn recv(&self) -> Value {
        let line = self.lines.recv_timeout(TIMEOUT).expect("no reply from MCP server");
        let v: Value = serde_json::from_str(&line).unwrap_or_else(|e| panic!("stdout line is not JSON ({e}): {line}"));
        assert_eq!(v["jsonrpc"], "2.0", "{line}");
        v
    }

    fn request(&mut self, id: i64, method: &str, params: Value) -> Value {
        self.send(json!({ "jsonrpc": "2.0", "id": id, "method": method, "params": params }));
        let r = self.recv();
        assert_eq!(r["id"], id, "{r}");
        r
    }

    /// 關閉 stdin 後，server 必須自己結束
    fn close(mut self) {
        drop(self.stdin.take());
        let start = Instant::now();
        loop {
            if let Some(st) = self.child.try_wait().unwrap() {
                assert!(st.success(), "exit status {st}");
                break;
            }
            if start.elapsed() > TIMEOUT {
                let _ = self.child.kill();
                panic!("MCP server did not exit after stdin was closed");
            }
            std::thread::sleep(Duration::from_millis(50));
        }
        // 結束後不能再有任何輸出
        assert!(self.lines.try_recv().is_err());
    }
}

/// 檢查 inputSchema 是合法的 JSON Schema 物件：type=object、properties 是物件、required 都在 properties 裡、每個屬性都有 type
fn check_schema(name: &str, s: &Value) {
    assert_eq!(s["type"], "object", "{name}");
    let props = s["properties"].as_object().unwrap_or_else(|| panic!("{name}: properties must be an object"));
    for r in s.get("required").and_then(|r| r.as_array()).into_iter().flatten() {
        assert!(props.contains_key(r.as_str().unwrap()), "{name}: required {r} is not a property");
    }
    for (k, p) in props {
        let t = p["type"].as_str().unwrap_or_else(|| panic!("{name}.{k}: missing type"));
        assert!(["string", "integer", "number", "boolean", "array", "object"].contains(&t), "{name}.{k}: bad type {t}");
        if t == "array" {
            assert!(p["items"].is_object(), "{name}.{k}: array needs items");
        }
    }
}

#[test]
fn mcp_handshake_tools_list_and_errors() {
    let mut m = Mcp::start();
    // initialize 之前不能呼叫工具
    let r = m.request(1, "tools/call", json!({ "name": "measure_free", "arguments": {} }));
    assert!(r["error"]["code"].is_number(), "{r}");

    let r = m.request(2, "initialize", json!({ "protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": { "name": "test", "version": "0" } }));
    let res = &r["result"];
    assert_eq!(res["protocolVersion"], "2025-06-18");
    assert!(res["capabilities"]["tools"].is_object());
    assert_eq!(res["serverInfo"]["name"], "windows-pc-cleanup");
    m.send(json!({ "jsonrpc": "2.0", "method": "notifications/initialized" }));

    let r = m.request(3, "tools/list", json!({}));
    let tools = r["result"]["tools"].as_array().unwrap();
    assert!(tools.len() >= 10);
    for t in tools {
        let name = t["name"].as_str().unwrap();
        assert!(name.len() <= 128 && name.chars().all(|c| c.is_ascii_alphanumeric() || "_-.".contains(c)), "{name}");
        assert!(!t["description"].as_str().unwrap().is_empty(), "{name}");
        check_schema(name, &t["inputSchema"]);
    }

    assert_eq!(m.request(4, "ping", json!({}))["result"], json!({}));
    assert_eq!(m.request(5, "no/such/method", json!({}))["error"]["code"], -32601);
    assert_eq!(m.request(6, "tools/call", json!({ "name": "no_such_tool", "arguments": {} }))["error"]["code"], -32602);

    // 不合法的 JSON：回 parse error，id 為 null
    m.stdin.as_mut().unwrap().write_all(b"{oops\n").unwrap();
    m.stdin.as_mut().unwrap().flush().unwrap();
    let r = m.recv();
    assert_eq!(r["error"]["code"], -32700);
    assert!(r["id"].is_null());
    m.close();
}

#[test]
fn mcp_negotiates_unsupported_protocol_version() {
    let mut m = Mcp::start();
    let r = m.request(1, "initialize", json!({ "protocolVersion": "1900-01-01", "capabilities": {}, "clientInfo": { "name": "test", "version": "0" } }));
    let v = r["result"]["protocolVersion"].as_str().unwrap();
    assert!(["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"].contains(&v), "{v}");
    m.close();
}

/// 主控台版 pc-cleanup-cli.exe（不需要 --cli）
fn cli(args: &[&str]) -> (Value, i32) {
    run_json(Command::new(CLI_EXE).args(args))
}

/// 桌面版 pc-cleanup.exe --cli
fn gui_cli(args: &[&str]) -> (Value, i32) {
    run_json(Command::new(EXE).arg("--cli").args(args))
}

fn run_json(cmd: &mut Command) -> (Value, i32) {
    let out = cmd.args(["--lang", "en"]).env("PCC_SESSIONS_ROOT", temp_sessions()).stdin(Stdio::null()).output().unwrap();
    let text = String::from_utf8(out.stdout).unwrap();
    let v: Value = serde_json::from_str(&text).unwrap_or_else(|e| panic!("CLI stdout is not JSON ({e}): {text}"));
    (v, out.status.code().unwrap())
}

#[test]
fn cli_lists_the_same_tools_as_mcp_and_runs_read_only_tools() {
    let (v, code) = cli(&["list-tools"]);
    assert_eq!(code, 0);
    let names: Vec<&str> = v["tools"].as_array().unwrap().iter().map(|t| t["name"].as_str().unwrap()).collect();

    let mut m = Mcp::start();
    m.request(1, "initialize", json!({ "protocolVersion": "2025-11-25", "capabilities": {}, "clientInfo": { "name": "test", "version": "0" } }));
    let r = m.request(2, "tools/list", json!({}));
    let mcp_names: Vec<&str> = r["result"]["tools"].as_array().unwrap().iter().map(|t| t["name"].as_str().unwrap()).collect();
    assert_eq!(names, mcp_names);
    m.close();

    let (v, code) = cli(&["no_such_tool"]);
    assert_eq!(code, 2);
    assert_eq!(v["ok"], false);
    let (_, code) = cli(&["measure_free", "--json", "[1]"]);
    assert_eq!(code, 2);

    // 唯讀工具直接執行
    let (v, code) = cli(&["measure_free"]);
    assert_eq!(code, 0, "{v}");
    assert_eq!(v["ok"], true);
    assert_eq!(v["tool"], "measure_free");
}

#[test]
fn both_cli_entry_points_agree_and_misplaced_cli_flag_is_an_error() {
    let (a, code_a) = cli(&["list-tools"]);
    let (b, code_b) = gui_cli(&["list-tools"]);
    assert_eq!((code_a, code_b), (0, 0));
    assert_eq!(a["tools"], b["tools"]);
    // pc-cleanup-cli.exe 也接受開頭多一個 --cli
    let (_, code) = run_json(Command::new(CLI_EXE).args(["--cli", "list-tools"]).stdin(Stdio::null()));
    assert_eq!(code, 0);
    // --cli 不是第一個參數：不能開啟桌面版，要回參數錯誤
    let out = Command::new(EXE).args(["--lang", "en", "--cli", "list-tools"]).stdin(Stdio::null()).output().unwrap();
    assert_eq!(out.status.code(), Some(2));
    let v: Value = serde_json::from_slice(&out.stdout).unwrap();
    assert_eq!(v["ok"], false);
}

/// pc-cleanup-cli.exe 必須是主控台程式（PE subsystem = 3），shell 才會等它結束並取得結束代碼
#[test]
fn cli_executable_is_a_console_program() {
    let b = std::fs::read(CLI_EXE).unwrap();
    let pe = u32::from_le_bytes(b[0x3c..0x40].try_into().unwrap()) as usize;
    assert_eq!(&b[pe..pe + 4], b"PE\0\0");
    // optional header 從 pe+24 開始，Subsystem 欄位在 optional header 的第 68 個位元組（PE32 與 PE32+ 相同）
    let subsystem = u16::from_le_bytes(b[pe + 24 + 68..pe + 24 + 70].try_into().unwrap());
    assert_eq!(subsystem, 3, "IMAGE_SUBSYSTEM_WINDOWS_CUI");
}

/// scan_git_projects／scan_app_data 是唯讀工具；scan_git_projects 用 roots 掃一個暫存的小資料夾，確認參數會傳到腳本
#[test]
fn git_projects_and_app_data_tools_are_read_only_and_scan_git_projects_runs() {
    let mut m = Mcp::start();
    m.request(1, "initialize", json!({ "protocolVersion": "2025-11-25", "capabilities": {}, "clientInfo": { "name": "test", "version": "0" } }));
    let r = m.request(2, "tools/list", json!({}));
    let tools = r["result"]["tools"].as_array().unwrap();
    for n in ["scan_git_projects", "scan_app_data"] {
        let t = tools.iter().find(|t| t["name"] == n).unwrap_or_else(|| panic!("{n} missing"));
        assert_eq!(t["annotations"]["readOnlyHint"], true, "{n}");
        assert!(t["inputSchema"]["properties"].get("apply").is_none(), "{n}");
    }
    m.close();

    // 暫存資料夾裡放一個只有 .git 資料夾的假專案（腳本不執行 git、不讀 .git 內容，所以不需要真的 repo）
    // roots 不接受含 ~ 的路徑；CI 的暫存資料夾可能是 8.3 短檔名，所以先換成長檔名
    let base = std::env::temp_dir().join(format!("pcc-agent-git-{}", std::process::id()));
    std::fs::create_dir_all(base.join("fake-repo").join(".git")).unwrap();
    let base = long_path(&base);
    std::fs::write(base.join("fake-repo").join("README.md"), "x").unwrap();
    let roots = json!({ "roots": [base.to_string_lossy()], "maxDepth": 3 }).to_string();
    let (v, code) = cli(&["scan_git_projects", "--json", &roots]);
    let session = v["sessionDir"].as_str().map(std::path::PathBuf::from);
    let _ = std::fs::remove_dir_all(&base);
    if let Some(s) = session.filter(|s| s.starts_with(temp_sessions())) {
        let _ = std::fs::remove_dir_all(s);
    }
    assert_eq!(code, 0, "{v}");
    assert_eq!(v["data"]["gitRun"], false, "{v}");
    let projects = v["data"]["projects"].as_array().unwrap_or_else(|| panic!("{v}"));
    assert_eq!(projects.len(), 1, "{v}");
    assert_eq!(projects[0]["Name"], "fake-repo");
    assert_eq!(projects[0]["GitKind"], "dir");
}

/// 解析成長檔名的完整路徑（去掉 \\?\ 前綴）
fn long_path(p: &std::path::Path) -> std::path::PathBuf {
    let c = std::fs::canonicalize(p).unwrap();
    let s = c.to_string_lossy();
    std::path::PathBuf::from(s.strip_prefix(r"\\?\").unwrap_or(&s))
}

/// 惡意的 roots（UNC、含 ~ 的短檔名、\\?\）要在建立工作階段或執行 PowerShell 之前就被拒絕，不能等網路逾時
#[test]
fn unsafe_roots_are_rejected_before_anything_runs() {
    let sessions = std::env::temp_dir().join(format!("pcc-agent-unsafe-{}", std::process::id()));
    let mut m = Mcp::start_in(&sessions);
    m.request(1, "initialize", json!({ "protocolVersion": "2025-11-25", "capabilities": {}, "clientInfo": { "name": "test", "version": "0" } }));
    let mut id = 2;
    for tool in ["scan_git_projects", "scan_dev_artifacts", "scan_large_items"] {
        // 含 <user> 的值會先被換回真實使用者名稱（Redactor::restore），那一步也不能探測 UNC
        for root in [r"\\127.0.0.1\nosuchshare\ABCDEF~1", "//127.0.0.1/nosuchshare/ABCDEF~1", r"\\?\UNC\127.0.0.1\nosuchshare\x", r"C:\PROGRA~1", r"\\127.0.0.1\nosuchshare\<user>", r"\\localhost\nosuchshare\<USER>\x"] {
            let t = Instant::now();
            let r = m.request(id, "tools/call", json!({ "name": tool, "arguments": { "roots": [root] } }));
            id += 1;
            assert_eq!(r["result"]["isError"], true, "{tool} {root}: {r}");
            assert!(r["result"]["content"][0]["text"].as_str().unwrap().contains("Path argument rejected"), "{tool} {root}: {r}");
            assert!(t.elapsed() < Duration::from_secs(2), "{tool} {root}: {:?}", t.elapsed());
        }
    }
    // 其他路徑參數（整理計畫、紀錄、隔離資料夾、整理根目錄、清理路徑）：不需要 apply 也不能在檢查前開啟 UNC
    for (tool, key) in [("organize_apply", "plan"), ("organize_apply", "quarantineDir"), ("organize_undo", "log"), ("organize_plan", "root"), ("clear_folder", "path"), ("clean_old_files", "path")] {
        for bad in [r"\\127.0.0.1\nosuchshare\organize-log-x.csv", r"\\?\UNC\127.0.0.1\x\organize-plan-x.csv", r"\\.\C:\x", r"\\127.0.0.1\nosuchshare\<user>\organize-log-x.csv", r"\\localhost\nosuchshare\<USER>\organize-plan-x.csv"] {
            let t = Instant::now();
            let r = m.request(id, "tools/call", json!({ "name": tool, "arguments": { key: bad } }));
            id += 1;
            assert_eq!(r["result"]["isError"], true, "{tool}.{key} {bad}: {r}");
            assert!(r["result"]["content"][0]["text"].as_str().unwrap().contains("Path argument rejected"), "{tool}.{key} {bad}: {r}");
            assert!(t.elapsed() < Duration::from_secs(2), "{tool}.{key} {bad}: {:?}", t.elapsed());
        }
    }
    m.close();
    // 沒有建立任何工作階段（代表沒有執行 PowerShell）
    assert!(!sessions.exists(), "sessions folder was created");
}

/// 從 PowerShell 7 啟動本程式時，行程帶著 PS 7 的 PSModulePath。內嵌腳本是用 Windows PowerShell 5.1 執行的，
/// 繼承到這個值會讓它先找到 PS 7 那份 Microsoft.PowerShell.Utility，Get-FileHash 就用不了
/// （5.1 會用自己的 DLL 把那份 7.0.0.0 的資訊清單載入成功，但 Get-FileHash 在 5.1 是 psm1 裡的函式，不在 DLL 裡）。
/// 這裡只在啟動的子行程上設定 PSModulePath（不改這個測試行程、使用者或系統的環境變數），
/// 用 fixtures 裡形狀相同的假模組重現同樣的情況，所以不需要真的安裝 PowerShell 7
#[test]
fn embedded_scripts_do_not_inherit_the_callers_ps_module_path() {
    let base = std::env::temp_dir().join(format!("pcc-agent-modpath-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&base);
    // 排在 Windows PowerShell 自己的模組前面、形狀和 PowerShell 7 那份相同的 Microsoft.PowerShell.Utility
    let fake = base.join("modules");
    let module = fake.join("Microsoft.PowerShell.Utility");
    std::fs::create_dir_all(&module).unwrap();
    std::fs::write(module.join("Microsoft.PowerShell.Utility.psd1"), include_str!("fixtures/ps7-like-utility.psd1")).unwrap();
    let ps_home = std::path::PathBuf::from(std::env::var_os("SystemRoot").unwrap()).join(r"System32\WindowsPowerShell\v1.0");
    let module_path = std::env::join_paths([fake.clone(), ps_home.join("Modules")]).unwrap();

    // 前提：直接用這個 PSModulePath 啟動 Windows PowerShell，Get-FileHash 真的用不了（否則後面的檢查沒有意義）。
    // 先用一個一般的指令（ConvertTo-Json）讓模組載入，和腳本實際執行時的情況相同
    let probe = Command::new(ps_home.join("powershell.exe"))
        .args(["-NoProfile", "-NonInteractive", "-Command", "$null = ConvertTo-Json 1; [bool](Get-Command Get-FileHash -ErrorAction SilentlyContinue)"])
        .env("PSModulePath", &module_path)
        .stdin(Stdio::null())
        .output()
        .unwrap();
    assert_eq!(String::from_utf8_lossy(&probe.stdout).trim(), "False", "這個 PSModulePath 沒有重現問題：{}", String::from_utf8_lossy(&probe.stderr));

    let sessions = base.join("sessions");
    let run = |args: &[&str]| -> (Value, i32) {
        let out = Command::new(CLI_EXE).args(args).args(["--lang", "en"]).env("PCC_SESSIONS_ROOT", &sessions).env("PSModulePath", &module_path).stdin(Stdio::null()).output().unwrap();
        let text = String::from_utf8(out.stdout).unwrap();
        (serde_json::from_str(&text).unwrap_or_else(|e| panic!("CLI stdout is not JSON ({e}): {text}")), out.status.code().unwrap())
    };
    let (v, code) = run(&["start_session"]);
    assert_eq!(code, 0, "{v}");
    let session = v["sessionDir"].as_str().unwrap().to_string();
    // build_report 會替工作階段資料夾裡的每個檔案算 SHA256（Get-FileHash）
    let (v, code) = run(&["build_report", "--session", &session]);
    assert_eq!(code, 0, "{v}");
    let output = v["output"].as_str().unwrap();
    assert!(!output.lines().any(|l| l.starts_with("ERROR:")), "{output}");
    let report = std::fs::read_to_string(std::path::Path::new(&session).join("report.html")).unwrap();
    let has_sha256 = report.split("<code>").any(|part| part.split("</code>").next().is_some_and(|c| c.len() == 64 && c.bytes().all(|b| b.is_ascii_hexdigit())));
    assert!(has_sha256, "報告裡沒有 SHA256");
    // organize_plan 用同一個指令比對內容，找出重複檔（Get-FileHash 用不了時一個也找不到，工具仍回 ok: true）
    let root = duplicate_files(&base);
    let (v, code) = run(&["organize_plan", "--session", &session, "--json", &json!({ "root": root }).to_string()]);
    assert_eq!(code, 0, "{v}");
    assert_eq!(v["errorLines"], 0, "{v}");
    assert_eq!(duplicate_rows(&v), 1, "{v}");
    let _ = std::fs::remove_dir_all(&base);
}

/// 在 base 底下建立一個放了兩份相同內容檔案的資料夾，給 organize_plan 用。
/// 修改時間設在一天前：organize-plan.ps1 不處理最近 10 分鐘內修改過的檔案
fn duplicate_files(base: &std::path::Path) -> std::path::PathBuf {
    let root = base.join("to-organize");
    std::fs::create_dir_all(&root).unwrap();
    for name in ["photo.jpg", "photo (1).jpg"] {
        let mut f = std::fs::File::create(root.join(name)).unwrap();
        f.write_all(b"same content").unwrap();
        f.set_modified(std::time::SystemTime::now() - Duration::from_secs(24 * 3600)).unwrap();
    }
    // root 不接受含 ~ 的路徑；CI 的暫存資料夾可能是 8.3 短檔名
    long_path(&root)
}

/// organize_plan 的結果中，因為內容重複而要移除的列數（Keep 是保留的那一份，只有重複檔才有）
fn duplicate_rows(v: &Value) -> usize {
    v["data"]["rows"].as_array().unwrap_or_else(|| panic!("{v}")).iter().filter(|r| r["Action"] == "Recycle" && r["Keep"].as_str().is_some_and(|k| k.ends_with("photo.jpg"))).count()
}

/// 腳本遇到非終止錯誤、但結束代碼仍是 0 時，呼叫端要看得出來：CLI 的 errorLines、MCP 的 _meta.errorLines 與文字說明；
/// ok、isError 與結束代碼不變。
/// 做法：用不共用的方式開著其中一個檔案，organize_plan 算雜湊時 Get-FileHash 會寫出一筆非終止錯誤
#[test]
fn script_errors_are_counted_when_the_tool_still_succeeds() {
    use std::os::windows::fs::OpenOptionsExt;
    let base = std::env::temp_dir().join(format!("pcc-agent-errlines-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&base);
    let root = duplicate_files(&base);
    let sessions = base.join("sessions");
    let args = json!({ "root": root });
    let plan = || -> (Value, i32) {
        let out = Command::new(CLI_EXE).args(["organize_plan", "--json", &args.to_string(), "--lang", "en"]).env("PCC_SESSIONS_ROOT", &sessions).stdin(Stdio::null()).output().unwrap();
        (serde_json::from_slice(&out.stdout).unwrap(), out.status.code().unwrap())
    };
    let mut m = Mcp::start_in(&sessions);
    m.request(1, "initialize", json!({ "protocolVersion": "2025-11-25", "capabilities": {}, "clientInfo": { "name": "test", "version": "0" } }));

    // 沒有錯誤：找得到重複檔，errorLines 是 0，MCP 文字沒有多出說明
    let (v, code) = plan();
    assert_eq!((code, &v["ok"], &v["errorLines"], duplicate_rows(&v)), (0, &json!(true), &json!(0), 1), "{v}");
    let r = m.request(2, "tools/call", json!({ "name": "organize_plan", "arguments": args }));
    assert_eq!((&r["result"]["isError"], &r["result"]["_meta"]["errorLines"]), (&json!(false), &json!(0)), "{r}");
    assert!(!r["result"]["content"][0]["text"].as_str().unwrap().contains("error(s)"), "{r}");

    // 有一筆錯誤：工具仍然成功，但重複檔沒有被找出來
    let locked = std::fs::OpenOptions::new().read(true).share_mode(0).open(root.join("photo (1).jpg")).unwrap();
    let (v, code) = plan();
    let r = m.request(3, "tools/call", json!({ "name": "organize_plan", "arguments": args }));
    drop(locked);
    m.close();
    assert_eq!((code, &v["ok"], &v["exitCode"], &v["errorLines"], duplicate_rows(&v)), (0, &json!(true), &json!(0), &json!(1), 0), "{v}");
    assert_eq!(v["output"].as_str().unwrap().lines().filter(|l| l.starts_with("ERROR: ")).count(), 1, "{v}");
    assert_eq!((&r["result"]["isError"], &r["result"]["_meta"]["errorLines"]), (&json!(false), &json!(1)), "{r}");
    let text = r["result"]["content"][0]["text"].as_str().unwrap();
    assert!(text.starts_with("[note] The script reported 1 error(s)") && text.contains("\nERROR: ") && text.contains("[data]"), "{text}");
    let _ = std::fs::remove_dir_all(&base);
}

/// clear_folder／clean_old_files／organize_apply 只能處理目前工作階段裡已有的清單或計畫：
/// 還沒有工作階段時直接拒絕，不建立新的工作階段（也就不執行 PowerShell），不留下空的工作階段資料夾
#[test]
fn tools_that_need_session_content_do_not_create_a_session() {
    let sessions = std::env::temp_dir().join(format!("pcc-agent-nosession-{}", std::process::id()));
    let mut m = Mcp::start_in(&sessions);
    m.request(1, "initialize", json!({ "protocolVersion": "2025-11-25", "capabilities": {}, "clientInfo": { "name": "test", "version": "0" } }));
    let cases = [
        ("clear_folder", json!({ "path": r"C:\PROGRA~1" }), "Run scan_cleanup_targets first"),
        ("clean_old_files", json!({ "path": r"C:\Windows\Temp" }), "Run scan_cleanup_targets first"),
        // 本機、但不在工作階段裡的計畫檔：先用字串拒絕，不會為了檢查而建立工作階段
        ("organize_apply", json!({ "plan": r"C:\Windows\organize-plan-1.csv" }), "Only organize-plan-*.csv files in the current session"),
        ("organize_apply", json!({ "quarantineDir": r"C:\Windows\Temp\_q" }), "Run organize_plan first"),
        ("organize_apply", json!({}), "Run organize_plan first"),
    ];
    for (i, (tool, args, expect)) in cases.iter().enumerate() {
        let t = Instant::now();
        let r = m.request(2 + i as i64, "tools/call", json!({ "name": tool, "arguments": args }));
        assert_eq!(r["result"]["isError"], true, "{tool} {args}: {r}");
        assert!(r["result"]["content"][0]["text"].as_str().unwrap().contains(expect), "{tool} {args}: {r}");
        assert!(t.elapsed() < Duration::from_secs(2), "{tool} {args}: {:?}", t.elapsed());
    }
    // log_action 不標唯讀（會把呼叫端的文字寫進報告），其他沒有 apply 的工具仍是唯讀；工具總數不變
    let r = m.request(20, "tools/list", json!({}));
    let tools = r["result"]["tools"].as_array().unwrap();
    assert_eq!(tools.len(), 20);
    let log_action = tools.iter().find(|t| t["name"] == "log_action").unwrap();
    assert_eq!(log_action["annotations"], json!({ "readOnlyHint": false, "destructiveHint": false, "openWorldHint": false }));
    assert_eq!(tools.iter().filter(|t| t["annotations"]["readOnlyHint"] == true).count(), 15);
    m.close();
    assert!(!sessions.exists(), "sessions folder was created");

    // 命令列也一樣；沒有工作階段，所以輸出的 sessionDir 是 null
    let out = Command::new(CLI_EXE).args(["clear_folder", "--arg", r"path=C:\PROGRA~1", "--lang", "en"]).env("PCC_SESSIONS_ROOT", &sessions).stdin(Stdio::null()).output().unwrap();
    let v: Value = serde_json::from_slice(&out.stdout).unwrap();
    assert_eq!(out.status.code(), Some(1), "{v}");
    assert!(v["error"].as_str().unwrap().contains("Run scan_cleanup_targets first"), "{v}");
    assert!(v["sessionDir"].is_null(), "{v}");
    // 工具沒有執行：輸出形狀維持不變，沒有 errorLines
    assert!(v.get("errorLines").is_none(), "{v}");
    assert!(!sessions.exists(), "sessions folder was created");
}

#[test]
fn session_root_with_tilde_is_not_rejected_as_short_name() {
    // 使用者名稱含 ~ 時，工作階段根資料夾本身就含 ~；這段前綴裡的 ~ 不能讓 plan／log 被拒
    let base = std::env::temp_dir().join(format!("pcc-agent-tilde-{}", std::process::id()));
    let sessions = base.join("JOHN~1").join("PCCleanup");
    let mut m = Mcp::start_in(&sessions);
    m.request(1, "initialize", json!({ "protocolVersion": "2025-11-25", "capabilities": {}, "clientInfo": { "name": "test", "version": "0" } }));
    let log = sessions.join("20250101-000000").join("organize-log-1.csv");
    let r = m.request(2, "tools/call", json!({ "name": "organize_undo", "arguments": { "log": log.to_string_lossy() } }));
    let text = r["result"]["content"][0]["text"].as_str().unwrap().to_string();
    assert_eq!(r["result"]["isError"], true, "{r}");
    assert!(!text.contains("Path argument rejected") && text.contains("not found"), "{text}");
    // 前綴以外的 ~ 仍然拒絕
    let bad = sessions.join("PROGRA~1").join("organize-log-1.csv");
    let r = m.request(3, "tools/call", json!({ "name": "organize_undo", "arguments": { "log": bad.to_string_lossy() } }));
    assert!(r["result"]["content"][0]["text"].as_str().unwrap().contains("Path argument rejected"), "{r}");
    m.close();
    assert!(!base.exists(), "nothing should be created");
}
