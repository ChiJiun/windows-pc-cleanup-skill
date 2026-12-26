//! `pc-cleanup.exe --mcp`：以 stdio 提供 MCP server，讓 Claude Desktop、Claude Code、Codex、Cursor、VS Code 等用戶端呼叫清理工具。
//! - stdout 只能輸出 JSON-RPC 訊息（每行一則）；腳本輸出都由 scripts::run 收集，不會直接流到 stdout。
//! - 工具清單直接取自 tools::specs()，和桌面版、內建 AI 共用，新增的工具會自動出現。
//! - 會改動電腦的動作一樣會跳出 Windows 確認視窗（在 tools::run_tool 裡強制）。
//! - tools/call 在背景執行緒依序執行，讀取迴圈可以繼續回應 ping 與取消通知；
//!   用戶端有給 progressToken 時，長時間工具每隔一段時間送出 notifications/progress。
//! - 只實作以 initialize 交握的協定版本（2025-11-25 以前）。新式（2026-07-28 起）用戶端會先送 server/discover，
//!   這裡不論是否已 initialize 都回 -32601（method not found），依規格它們會改用 initialize。

use crate::confirm::Origin;
use crate::tools::{self, Core, ToolResult};
use serde_json::{Value, json};
use std::collections::HashSet;
use std::io::{BufRead, Write};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, mpsc};
use std::time::{Duration, Instant};

/// 支援的協定版本（新到舊）。用戶端要求的版本在清單裡就照用，否則回最新的，由用戶端決定要不要斷線。
pub(crate) const SUPPORTED_PROTOCOLS: &[&str] = &["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"];

/// 長時間工具送出進度通知的間隔
const PROGRESS_INTERVAL: Duration = Duration::from_secs(10);

/// 單一工具結果放進 MCP 回應時，data（JSON）最多保留的字元數
const MAX_DATA_CHARS: usize = 20_000;

/// 新式用戶端的探測方法；本 server 不支援，固定回 method not found
const DISCOVER: &str = "server/discover";

fn instructions(lang: &str) -> &'static str {
    if lang == "en" {
        "Windows PC Cleanup tools. Look, then ask, then act: scan with read-only tools first, explain findings to the user, and only call tools with apply=true after the user agrees. Every apply=true call shows a Windows confirmation dialog on this PC; if the user cancels, do not retry or work around it. clear_folder/clean_old_files only accept items from scan_cleanup_targets. Never open personal sensitive files. scan_large_items, scan_installed_apps, scan_dev_artifacts, scan_app_data and health_check can take several minutes; tell the user before calling them. scan_git_projects never runs git, so it cannot tell whether a repository is pushed; tell the user to check that themselves. Results contain local paths and are returned unredacted."
    } else {
        "Windows 電腦清理工具。先看、後問、再動：先用唯讀工具掃描並向使用者說明，使用者同意後才用 apply=true。每個 apply=true 都會在這台電腦跳出 Windows 確認視窗；使用者取消時不要重試或繞過。clear_folder／clean_old_files 只接受 scan_cleanup_targets 列出的項目。不要開啟個人敏感檔案。scan_large_items、scan_installed_apps、scan_dev_artifacts、scan_app_data、health_check 可能要數分鐘，呼叫前先告訴使用者。scan_git_projects 不執行 git，無法判斷專案是否已推送，要請使用者自行確認。結果含本機路徑，不會遮蔽。"
    }
}

fn negotiate(requested: Option<&str>) -> &'static str {
    SUPPORTED_PROTOCOLS.iter().copied().find(|v| Some(*v) == requested).unwrap_or(SUPPORTED_PROTOCOLS[0])
}

/// 有 apply 參數的工具會改動電腦（apply=true 時跳確認視窗）。依 schema 推導，新工具不用另外登記。
pub(crate) fn is_mutating(schema: &Value) -> bool {
    schema.get("properties").and_then(|p| p.get("apply")).is_some()
}

/// 沒有 apply、但會把呼叫端給的文字寫進工作階段報告的工具。不刪除也不搬移任何檔案（destructiveHint: false），
/// 但不標成唯讀：用戶端可能不經詢問就呼叫唯讀工具，而這裡寫入的文字會出現在使用者之後看的報告裡。
pub(crate) fn writes_caller_text(name: &str) -> bool {
    name == "log_action"
}

pub(crate) fn tool_list(lang: &str) -> Vec<Value> {
    tools::specs()
        .iter()
        .map(|t| {
            // 沒有 apply 參數的工具不會刪除或搬移使用者檔案（只讀取，或寫入本程式自己的工作階段資料夾）
            let annotations = if is_mutating(&t.schema) {
                json!({ "readOnlyHint": false, "destructiveHint": true, "openWorldHint": false })
            } else if writes_caller_text(t.name) {
                json!({ "readOnlyHint": false, "destructiveHint": false, "openWorldHint": false })
            } else {
                json!({ "readOnlyHint": true, "openWorldHint": false })
            };
            json!({ "name": t.name, "description": t.description(lang), "inputSchema": t.schema, "annotations": annotations })
        })
        .collect()
}

/// 腳本有回報錯誤（output 裡有 ERROR: 開頭的行）時，放在文字結果最前面的說明；沒有時是 None
fn error_lines_note(n: usize, zh: bool) -> Option<String> {
    match (n, zh) {
        (0, _) => None,
        (_, true) => Some(format!("[注意] 腳本回報了 {n} 個錯誤，結果可能不完整或不正確；見輸出中以 ERROR: 開頭的行。")),
        (_, false) => Some(format!("[note] The script reported {n} error(s); the result may be incomplete or wrong. See the lines starting with ERROR: in the output.")),
    }
}

/// 把工具結果轉成 CallToolResult。isError 只看 ok，腳本的非終止錯誤不會讓它變成 true。
/// errorLines 放在 `_meta`，不放 structuredContent：部分用戶端（例如 Claude Code）看到 structuredContent
/// 就只把它交給模型、丟掉 content 的文字，只放一個數字會讓模型看不到工具輸出。
fn tool_result(r: &ToolResult, zh: bool) -> Value {
    let mut text = String::new();
    if let Some(note) = error_lines_note(r.error_lines, zh) {
        text.push_str(&note);
        text.push_str("\n\n");
    }
    text.push_str(&r.output);
    if !r.data.is_null() {
        let full = r.data.to_string();
        let data: String = full.chars().take(MAX_DATA_CHARS).collect();
        text.push_str("\n\n[data]\n");
        text.push_str(&data);
        if data.len() < full.len() {
            text.push_str(&format!("\n[data truncated: showing the first {MAX_DATA_CHARS} of {} characters; the full result is in the session folder]", full.chars().count()));
        }
    }
    json!({ "content": [{ "type": "text", "text": text }], "isError": !r.ok, "_meta": { "errorLines": r.error_lines } })
}

/// 執行工具，回傳 MCP 的 CallToolResult。工具本身的錯誤用 isError 表示（不是 JSON-RPC 錯誤）。
fn call_tool(core: &Core, name: &str, args: &Value) -> Value {
    // 注意：這個 catch_unwind 只在 debug／測試建置有效。release 版是 panic = "abort"（見 Cargo.toml），
    // 工具 panic 時攔不到，程式會直接結束，用戶端看到的是 server 斷線，不會收到下面的 internal error。
    // 保留它是為了開發時不讓一次 panic 把背景執行緒弄掉（之後的 tools/call 就都不會有回應）；
    // 不能把它當成發布版的保護，工具程式碼本身不可以 panic。
    let run = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| tools::run_tool(core, name, args, &Origin::Mcp)));
    match run {
        Ok(Ok(r)) => tool_result(&r, core.lang() != "en"),
        Ok(Err(e)) => json!({ "content": [{ "type": "text", "text": e }], "isError": true }),
        Err(_) => json!({ "content": [{ "type": "text", "text": format!("internal error while running {name}") }], "isError": true }),
    }
}

fn reply(id: &Value, result: Value) -> Value {
    json!({ "jsonrpc": "2.0", "id": id, "result": result })
}

fn error(id: &Value, code: i64, message: impl Into<String>) -> Value {
    json!({ "jsonrpc": "2.0", "id": id, "error": { "code": code, "message": message.into() } })
}

struct Job {
    id: Value,
    name: String,
    args: Value,
    progress_token: Option<Value>,
}

enum Dispatch {
    Reply(Value),
    Run(Job),
    Nothing,
}

type Out = Arc<Mutex<Box<dyn Write + Send>>>;

struct Server {
    core: Core,
    out: Out,
    initialized: AtomicBool,
    /// 已排隊或執行中的 tools/call request id（以 JSON 字串表示，區分 1 和 "1"）
    pending: Mutex<HashSet<String>>,
    /// 用戶端取消、而且還在 pending 裡的 request id；回應或略過後移除
    cancelled: Mutex<HashSet<String>>,
    /// stdin 已關閉：排隊中的工具不再執行
    closing: AtomicBool,
}

impl Server {
    fn new(core: Core, out: Box<dyn Write + Send>) -> Self {
        Server { core, out: Arc::new(Mutex::new(out)), initialized: AtomicBool::new(false), pending: Mutex::new(HashSet::new()), cancelled: Mutex::new(HashSet::new()), closing: AtomicBool::new(false) }
    }

    /// 整行寫出並 flush；多個執行緒共用同一個 stdout，鎖住才不會交錯
    fn send(&self, msg: &Value) -> bool {
        let Ok(mut o) = self.out.lock() else { return false };
        writeln!(o, "{msg}").and_then(|_| o.flush()).is_ok()
    }

    fn is_cancelled(&self, id: &Value) -> bool {
        self.cancelled.lock().map(|c| c.contains(&id.to_string())).unwrap_or(false)
    }

    /// 只記錄還在排隊或執行中的呼叫；已完成或不存在的 id 不記，避免集合無限增長
    fn cancel(&self, id: &Value) {
        let key = id.to_string();
        if self.pending.lock().map(|p| p.contains(&key)).unwrap_or(false)
            && let Ok(mut c) = self.cancelled.lock()
        {
            c.insert(key);
        }
    }

    /// 呼叫結束（回應或略過）後清掉記錄
    fn finish(&self, id: &Value) {
        let key = id.to_string();
        if let Ok(mut p) = self.pending.lock() {
            p.remove(&key);
        }
        if let Ok(mut c) = self.cancelled.lock() {
            c.remove(&key);
        }
    }

    fn dispatch(&self, msg: &Value) -> Dispatch {
        let Some(obj) = msg.as_object() else {
            return Dispatch::Reply(error(&Value::Null, -32600, "invalid request"));
        };
        let id = obj.get("id").cloned();
        // MCP 規定 request id 不能是 null（JSON-RPC 的 id 也只能是字串或數字）
        if id.as_ref().is_some_and(|i| !(i.is_string() || i.is_number())) {
            return Dispatch::Reply(error(&Value::Null, -32600, "invalid request: id must be a string or a number"));
        }
        let Some(method) = obj.get("method").and_then(|m| m.as_str()) else {
            // 用戶端回給我們的 response（這個 server 不會送 request，照理不會出現），不回應
            if obj.contains_key("result") || obj.contains_key("error") {
                return Dispatch::Nothing;
            }
            return Dispatch::Reply(error(&id.unwrap_or(Value::Null), -32600, "invalid request: missing method"));
        };
        let params = obj.get("params").cloned().unwrap_or(json!({}));
        // 沒有 id 的是通知，不回應
        let Some(id) = id else {
            if method == "notifications/cancelled"
                && let Some(rid) = params.get("requestId")
            {
                self.cancel(rid);
            }
            return Dispatch::Nothing;
        };
        let lang = self.core.lang();
        // initialize 之前只接受 initialize 與 ping，避免沒交握的用戶端（例如新式用戶端）直接觸發工具
        if !self.initialized.load(Ordering::SeqCst) && !matches!(method, "initialize" | "ping" | DISCOVER) {
            return Dispatch::Reply(error(&id, -32600, format!("server not initialized: send initialize first (supported protocol versions: {})", SUPPORTED_PROTOCOLS.join(", "))));
        }
        match method {
            "initialize" => {
                self.initialized.store(true, Ordering::SeqCst);
                Dispatch::Reply(reply(
                    &id,
                    json!({
                        "protocolVersion": negotiate(params.get("protocolVersion").and_then(|v| v.as_str())),
                        "capabilities": { "tools": { "listChanged": false } },
                        "serverInfo": { "name": "windows-pc-cleanup", "title": "Windows PC Cleanup", "version": env!("CARGO_PKG_VERSION") },
                        "instructions": instructions(&lang),
                    }),
                ))
            }
            "ping" => Dispatch::Reply(reply(&id, json!({}))),
            "tools/list" => Dispatch::Reply(reply(&id, json!({ "tools": tool_list(&lang) }))),
            "tools/call" => {
                let Some(name) = params.get("name").and_then(|n| n.as_str()) else {
                    return Dispatch::Reply(error(&id, -32602, "missing tool name"));
                };
                if !tools::specs().iter().any(|t| t.name == name) {
                    return Dispatch::Reply(error(&id, -32602, format!("unknown tool: {name}")));
                }
                let args = match params.get("arguments") {
                    None | Some(Value::Null) => json!({}),
                    Some(a @ Value::Object(_)) => a.clone(),
                    Some(_) => return Dispatch::Reply(error(&id, -32602, "arguments must be an object")),
                };
                let progress_token = params.get("_meta").and_then(|m| m.get("progressToken")).filter(|t| t.is_string() || t.is_number()).cloned();
                if let Ok(mut p) = self.pending.lock() {
                    p.insert(id.to_string());
                }
                Dispatch::Run(Job { id, name: name.to_string(), args, progress_token })
            }
            "resources/list" => Dispatch::Reply(reply(&id, json!({ "resources": [] }))),
            "prompts/list" => Dispatch::Reply(reply(&id, json!({ "prompts": [] }))),
            _ => Dispatch::Reply(error(&id, -32601, format!("method not found: {method}"))),
        }
    }

    /// 執行一個工具；執行期間依 progressToken 定期送出進度通知。被取消的 request 不回應。
    fn run_job(&self, job: Job) {
        if self.is_cancelled(&job.id) || self.closing.load(Ordering::SeqCst) {
            self.finish(&job.id);
            return;
        }
        let (stop_tx, stop_rx) = mpsc::channel::<()>();
        let result = std::thread::scope(|s| {
            if let Some(token) = &job.progress_token {
                let (token, id, name) = (token.clone(), job.id.clone(), job.name.clone());
                let zh = self.core.lang() != "en";
                s.spawn(move || {
                    let start = Instant::now();
                    while let Err(mpsc::RecvTimeoutError::Timeout) = stop_rx.recv_timeout(PROGRESS_INTERVAL) {
                        if self.is_cancelled(&id) {
                            break;
                        }
                        let secs = start.elapsed().as_secs();
                        let message = if zh { format!("{name} 仍在執行（已 {secs} 秒）") } else { format!("{name} is still running ({secs} s elapsed)") };
                        let n = json!({ "jsonrpc": "2.0", "method": "notifications/progress", "params": { "progressToken": token, "progress": secs, "message": message } });
                        if !self.send(&n) {
                            break;
                        }
                    }
                });
            }
            let r = call_tool(&self.core, &job.name, &job.args);
            let _ = stop_tx.send(());
            r
        });
        if !self.is_cancelled(&job.id) {
            self.send(&reply(&job.id, result));
        }
        self.finish(&job.id);
    }

    /// 處理一行輸入。單一訊息的 tools/call 交給背景執行緒；批次（舊版協定）就地依序處理，回應一個陣列。
    fn handle_line(&self, line: &[u8], jobs: &mpsc::Sender<Job>) {
        let msg = match serde_json::from_slice::<Value>(line) {
            Ok(v) => v,
            Err(e) => {
                self.send(&error(&Value::Null, -32700, format!("parse error: {e}")));
                return;
            }
        };
        match msg {
            Value::Array(batch) if !batch.is_empty() => {
                let out: Vec<Value> = batch
                    .iter()
                    .filter_map(|m| match self.dispatch(m) {
                        Dispatch::Reply(r) => Some(r),
                        Dispatch::Run(job) => {
                            let r = reply(&job.id, call_tool(&self.core, &job.name, &job.args));
                            self.finish(&job.id);
                            Some(r)
                        }
                        Dispatch::Nothing => None,
                    })
                    .collect();
                if !out.is_empty() {
                    self.send(&Value::Array(out));
                }
            }
            Value::Array(_) => {
                self.send(&error(&Value::Null, -32600, "invalid request: empty batch"));
            }
            m => match self.dispatch(&m) {
                Dispatch::Reply(r) => {
                    self.send(&r);
                }
                Dispatch::Run(job) => {
                    let _ = jobs.send(job);
                }
                Dispatch::Nothing => {}
            },
        }
    }
}

pub fn serve(core: Core) {
    let server = Server::new(core, Box::new(std::io::stdout()));
    let (tx, rx) = mpsc::channel::<Job>();
    std::thread::scope(|s| {
        let srv = &server;
        s.spawn(move || {
            for job in rx {
                srv.run_job(job);
            }
        });
        let stdin = std::io::stdin();
        for line in stdin.lock().split(b'\n') {
            let Ok(line) = line else { break };
            if line.iter().all(|b| b.is_ascii_whitespace()) {
                continue;
            }
            server.handle_line(&line, &tx);
        }
        // 用戶端關閉 stdin：不再執行排隊中的工具；執行中的工具（PowerShell 子程序）跑完後結束
        server.closing.store(true, Ordering::SeqCst);
        drop(tx);
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    /// 測試用的輸出：把 server 寫出的每一行收集起來
    #[derive(Clone, Default)]
    struct Buf(Arc<Mutex<Vec<u8>>>);
    impl Write for Buf {
        fn write(&mut self, b: &[u8]) -> std::io::Result<usize> {
            self.0.lock().unwrap().extend_from_slice(b);
            Ok(b.len())
        }
        fn flush(&mut self) -> std::io::Result<()> {
            Ok(())
        }
    }
    impl Buf {
        fn lines(&self) -> Vec<Value> {
            String::from_utf8(self.0.lock().unwrap().clone()).unwrap().lines().map(|l| serde_json::from_str(l).unwrap()).collect()
        }
    }

    fn server() -> (Server, Buf) {
        let buf = Buf::default();
        (Server::new(Core::new(), Box::new(buf.clone())), buf)
    }

    fn reply_of(s: &Server, msg: Value) -> Value {
        match s.dispatch(&msg) {
            Dispatch::Reply(r) => r,
            _ => panic!("expected a reply for {msg}"),
        }
    }

    #[test]
    fn notifications_get_no_reply_and_unknown_methods_error() {
        let (s, _) = server();
        reply_of(&s, json!({ "jsonrpc": "2.0", "id": 0, "method": "initialize", "params": {} }));
        assert!(matches!(s.dispatch(&json!({ "jsonrpc": "2.0", "method": "notifications/initialized" })), Dispatch::Nothing));
        let r = reply_of(&s, json!({ "jsonrpc": "2.0", "id": 1, "method": "nope" }));
        assert_eq!(r["error"]["code"], -32601);
        let r = reply_of(&s, json!({ "jsonrpc": "2.0", "id": 2, "method": "tools/list" }));
        assert!(r["result"]["tools"].as_array().unwrap().len() >= 10);
    }

    #[test]
    fn protocol_version_is_negotiated() {
        assert_eq!(negotiate(Some("2025-06-18")), "2025-06-18");
        assert_eq!(negotiate(Some("2024-11-05")), "2024-11-05");
        assert_eq!(negotiate(Some("1900-01-01")), SUPPORTED_PROTOCOLS[0]);
        assert_eq!(negotiate(None), SUPPORTED_PROTOCOLS[0]);
    }

    #[test]
    fn requests_before_initialize_are_refused_except_ping() {
        let (s, _) = server();
        let r = reply_of(&s, json!({ "jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": { "name": "measure_free" } }));
        assert_eq!(r["error"]["code"], -32600);
        let r = reply_of(&s, json!({ "jsonrpc": "2.0", "id": 2, "method": "ping" }));
        assert_eq!(r["result"], json!({}));
        // 新式用戶端的探測：initialize 前後都回 method not found，讓它改用 initialize
        let r = reply_of(&s, json!({ "jsonrpc": "2.0", "id": 3, "method": "server/discover" }));
        assert_eq!(r["error"]["code"], -32601);
        reply_of(&s, json!({ "jsonrpc": "2.0", "id": 4, "method": "initialize" }));
        let r = reply_of(&s, json!({ "jsonrpc": "2.0", "id": 5, "method": "server/discover" }));
        assert_eq!(r["error"]["code"], -32601);
    }

    #[test]
    fn invalid_messages_and_client_responses() {
        let (s, _) = server();
        reply_of(&s, json!({ "jsonrpc": "2.0", "id": 0, "method": "initialize" }));
        // 用戶端的 response 不回應
        assert!(matches!(s.dispatch(&json!({ "jsonrpc": "2.0", "id": 5, "result": {} })), Dispatch::Nothing));
        assert_eq!(reply_of(&s, json!({ "jsonrpc": "2.0", "id": 6 }))["error"]["code"], -32600);
        assert_eq!(reply_of(&s, json!(42))["error"]["code"], -32600);
        // id 不能是 null 或物件
        let r = reply_of(&s, json!({ "jsonrpc": "2.0", "id": null, "method": "ping" }));
        assert_eq!(r["error"]["code"], -32600);
        assert!(r["id"].is_null());
        assert_eq!(reply_of(&s, json!({ "jsonrpc": "2.0", "id": {}, "method": "ping" }))["error"]["code"], -32600);
        let r = reply_of(&s, json!({ "jsonrpc": "2.0", "id": 7, "method": "tools/call", "params": { "name": "no_such_tool" } }));
        assert_eq!(r["error"]["code"], -32602);
        let r = reply_of(&s, json!({ "jsonrpc": "2.0", "id": 8, "method": "tools/call", "params": { "name": "measure_free", "arguments": [1] } }));
        assert_eq!(r["error"]["code"], -32602);
        // 正常的 tools/call 交給背景執行緒
        assert!(matches!(s.dispatch(&json!({ "jsonrpc": "2.0", "id": 9, "method": "tools/call", "params": { "name": "measure_free" } })), Dispatch::Run(_)));
    }

    #[test]
    fn parse_errors_and_batches() {
        let (s, buf) = server();
        let (tx, _rx) = mpsc::channel();
        s.handle_line(b"{not json", &tx);
        s.handle_line(br#"[{"jsonrpc":"2.0","id":1,"method":"initialize"},{"jsonrpc":"2.0","method":"notifications/initialized"},{"jsonrpc":"2.0","id":2,"method":"ping"}]"#, &tx);
        let out = buf.lines();
        assert_eq!(out[0]["error"]["code"], -32700);
        assert!(out[0]["id"].is_null());
        let batch = out[1].as_array().unwrap();
        assert_eq!(batch.len(), 2);
        assert_eq!(batch[1]["id"], 2);
    }

    #[test]
    fn cancelled_jobs_are_skipped_without_reply() {
        let (s, buf) = server();
        reply_of(&s, json!({ "jsonrpc": "2.0", "id": 0, "method": "initialize" }));
        // 排隊中的 "a"（不實際執行工具）
        let Dispatch::Run(job) = s.dispatch(&json!({ "jsonrpc": "2.0", "id": "a", "method": "tools/call", "params": { "name": "measure_free" } })) else { panic!() };
        assert!(matches!(s.dispatch(&json!({ "jsonrpc": "2.0", "method": "notifications/cancelled", "params": { "requestId": "a" } })), Dispatch::Nothing));
        // 取消的是字串 "a"，數字 1 不受影響；不存在的 id 不會被記錄
        s.dispatch(&json!({ "jsonrpc": "2.0", "method": "notifications/cancelled", "params": { "requestId": 99 } }));
        assert!(s.is_cancelled(&json!("a")));
        assert!(!s.is_cancelled(&json!(1)));
        assert!(!s.is_cancelled(&json!(99)));
        s.run_job(job);
        assert!(buf.lines().is_empty());
        // 略過後清掉記錄
        assert!(!s.is_cancelled(&json!("a")));
        assert!(s.pending.lock().unwrap().is_empty());
    }

    #[test]
    fn mutating_tools_are_annotated() {
        let list = tool_list("en");
        let get = |n: &str| list.iter().find(|t| t["name"] == n).unwrap().clone();
        assert_eq!(get("clear_folder")["annotations"]["destructiveHint"], true);
        assert_eq!(get("clear_folder")["annotations"]["readOnlyHint"], false);
        assert_eq!(get("scan_overview")["annotations"]["readOnlyHint"], true);
        for n in ["scan_git_projects", "scan_app_data", "scan_dev_artifacts", "scan_memory"] {
            assert_eq!(get(n)["annotations"]["readOnlyHint"], true, "{n}");
            assert!(get(n)["annotations"].get("destructiveHint").is_none(), "{n}");
            assert!(get(n)["inputSchema"]["properties"].get("apply").is_none(), "{n}");
        }
        // log_action 會把呼叫端給的文字寫進報告：不標唯讀，但也不是破壞性的動作
        assert_eq!(get("log_action")["annotations"], json!({ "readOnlyHint": false, "destructiveHint": false, "openWorldHint": false }));
        // 其餘沒有 apply 的工具都還是唯讀；有 apply 的都是破壞性
        for t in &list {
            let (name, a) = (t["name"].as_str().unwrap(), &t["annotations"]);
            let mutating = t["inputSchema"]["properties"].get("apply").is_some();
            assert_eq!(a["readOnlyHint"], !mutating && name != "log_action", "{name}");
            assert_eq!(a.get("destructiveHint").and_then(Value::as_bool), if mutating { Some(true) } else if name == "log_action" { Some(false) } else { None }, "{name}");
        }
        assert_eq!(list.len(), 20);
    }

    #[test]
    fn error_lines_are_in_meta_and_text_without_changing_is_error() {
        let result = |ok, error_lines| ToolResult { ok, error_lines, output: "line".into(), data: json!({ "a": 1 }), ..Default::default() };
        // 沒有錯誤：文字和以前完全一樣，只多了 _meta.errorLines = 0
        for zh in [true, false] {
            assert_eq!(tool_result(&result(true, 0), zh), json!({ "content": [{ "type": "text", "text": "line\n\n[data]\n{\"a\":1}" }], "isError": false, "_meta": { "errorLines": 0 } }));
        }
        // 有錯誤但工具回成功：isError 不變，文字最前面多一句，原本的內容都還在
        for (zh, expect) in [(true, "腳本回報了 3 個錯誤，結果可能不完整或不正確；"), (false, "The script reported 3 error(s); the result may be incomplete or wrong.")] {
            let r = tool_result(&result(true, 3), zh);
            assert_eq!((&r["isError"], &r["_meta"]["errorLines"]), (&json!(false), &json!(3)), "{r}");
            assert!(r.get("structuredContent").is_none(), "{r}");
            let text = r["content"][0]["text"].as_str().unwrap();
            assert!(text.lines().next().unwrap().contains(expect), "{text}");
            assert!(text.ends_with("\n\nline\n\n[data]\n{\"a\":1}"), "{text}");
        }
        assert_eq!(tool_result(&result(false, 1), false)["isError"], true);
    }

    #[test]
    fn tool_errors_are_reported_as_is_error_results() {
        // 路徑參數在字串檢查就被拒絕（不建立工作階段、不執行任何東西）：回 isError，不是 JSON-RPC 錯誤
        let core = Core::new();
        let r = call_tool(&core, "organize_undo", &json!({ "log": r"\\127.0.0.1\nosuchshare\organize-log-x.csv" }));
        assert_eq!(r["isError"], true, "{r}");
        assert!(r["content"][0]["text"].as_str().unwrap().contains("路徑參數不合格") || r["content"][0]["text"].as_str().unwrap().contains("Path argument rejected"), "{r}");
        // 工具沒有執行，回應維持原本的形狀，沒有 errorLines
        assert!(r.get("_meta").is_none(), "{r}");
        assert!(core.session.lock().unwrap().is_none());
    }
}
