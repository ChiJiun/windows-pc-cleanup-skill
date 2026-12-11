//! 整合測試：實際啟動 pc-cleanup.exe 的 --mcp 與 --cli 模式，確認 agent 能連上。
//! 只呼叫唯讀工具，不會改動電腦；工作階段資料夾導到暫存資料夾。

use serde_json::{Value, json};
use std::io::{BufRead, BufReader, Write};
use std::process::{Child, ChildStdin, Command, Stdio};
use std::sync::mpsc::{self, Receiver};
use std::time::{Duration, Instant};

const EXE: &str = env!("CARGO_BIN_EXE_pc-cleanup");
const TIMEOUT: Duration = Duration::from_secs(60);

/// 工作階段根資料夾指到暫存路徑（這裡用到的工具都不建立工作階段，資料夾不必存在）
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
        let mut child = Command::new(EXE)
            .args(["--mcp", "--lang", "en"])
            .env("PCC_SESSIONS_ROOT", temp_sessions())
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

fn cli(args: &[&str]) -> (Value, i32) {
    let out = Command::new(EXE).arg("--cli").args(args).args(["--lang", "en"]).env("PCC_SESSIONS_ROOT", temp_sessions()).stdin(Stdio::null()).output().unwrap();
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
