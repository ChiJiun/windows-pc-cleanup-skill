//! 內嵌 skill 的 PowerShell 腳本，執行前解壓到使用者的 LocalAppData，再用 Windows PowerShell 執行。
//! 每次執行前都會比對內容、不同就覆寫，避免執行到被改過或舊版本的腳本。

use base64::Engine;
use std::fs;
use std::os::windows::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

macro_rules! embed {
    ($($dir:literal / $name:literal),* $(,)?) => {
        &[ $( ($dir, $name, include_bytes!(concat!("../../../skills/pc-cleanup/", $dir, "/", $name)) as &[u8]) ),* ]
    };
}

/// (子資料夾, 檔名, 內容)
static FILES: &[(&str, &str, &[u8])] = embed![
    "scripts/windows" / "common.ps1",
    "scripts/windows" / "new-session.ps1",
    "scripts/windows" / "scan-overview.ps1",
    "scripts/windows" / "scan-cleanup-targets.ps1",
    "scripts/windows" / "scan-large-items.ps1",
    "scripts/windows" / "scan-system-items.ps1",
    "scripts/windows" / "scan-dev-artifacts.ps1",
    "scripts/windows" / "scan-installed-apps.ps1",
    "scripts/windows" / "scan-startup.ps1",
    "scripts/windows" / "scan-app-data.ps1",
    "scripts/windows" / "scan-git-projects.ps1",
    "scripts/windows" / "health-check.ps1",
    "scripts/windows" / "scan-memory.ps1",
    "scripts/windows" / "measure-free.ps1",
    "scripts/windows" / "clear-folder.ps1",
    "scripts/windows" / "clean-old-files.ps1",
    "scripts/windows" / "organize-plan.ps1",
    "scripts/windows" / "organize-apply.ps1",
    "scripts/windows" / "organize-undo.ps1",
    "scripts/windows" / "build-report.ps1",
    "scripts/windows" / "log-action.ps1",
    "assets" / "organize-rules.default.json",
    "assets" / "organize-rules.en.json",
];

const CREATE_NO_WINDOW: u32 = 0x0800_0000;

pub fn app_data_dir() -> PathBuf {
    dirs::data_local_dir().unwrap_or_else(std::env::temp_dir).join("WindowsPcCleanup")
}

/// 解壓腳本，回傳 runtime 根目錄（底下有 scripts\windows\ 與 assets\，和 skill 資料夾的相對位置相同，腳本用 ..\..\assets 找規則檔）。
pub fn ensure_extracted() -> Result<PathBuf, String> {
    let root = app_data_dir().join(format!("runtime-{}", env!("CARGO_PKG_VERSION")));
    for (dir, name, bytes) in FILES {
        let d = root.join(dir);
        fs::create_dir_all(&d).map_err(|e| format!("{}: {e}", d.display()))?;
        let p = d.join(name);
        if fs::read(&p).ok().as_deref() != Some(*bytes) {
            fs::write(&p, bytes).map_err(|e| format!("{}: {e}", p.display()))?;
        }
    }
    Ok(root)
}

pub fn scripts_dir(root: &Path) -> PathBuf {
    root.join("scripts").join("windows")
}

pub enum PsArg {
    Str(&'static str, String),
    Int(&'static str, i64),
    Arr(&'static str, Vec<String>),
    Switch(&'static str),
}

pub struct RunOutput {
    pub exit_code: i32,
    pub output: String,
}

/// PowerShell 單引號字串。單引號（含 PowerShell 也當成引號的彎引號）一律重複一次。
pub fn ps_quote(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 2);
    out.push('\'');
    for c in s.chars() {
        if matches!(c, '\'' | '\u{2018}' | '\u{2019}' | '\u{201A}' | '\u{201B}') {
            out.push(c);
        }
        out.push(c);
    }
    out.push('\'');
    out
}

/// 錯誤記錄在 output 裡的行首標記（build_command 與 run 加上），count_error_lines 依它計數
const ERROR_PREFIX: &str = "ERROR: ";

/// output 裡有幾行是用 ERROR_PREFIX 標記的錯誤。只看行首，一般輸出中間含「ERROR」字樣的行不算；
/// 一筆錯誤的訊息有多行時只有第一行有標記，算一筆。
/// 限制：標記和一般輸出混在同一份文字裡，腳本自己印出以「ERROR: 」開頭的行會被一起算進去
///（目前內嵌的腳本自己沒有這種輸出，只有 log_action 會照印呼叫端給的文字）。
/// 腳本自己攔下或隱藏的錯誤（try/catch、-ErrorAction SilentlyContinue）不在 output 裡，算不到。
pub fn count_error_lines(output: &str) -> usize {
    // 訊息是空白、又在輸出最後時，run 的 trim_end 會去掉標記結尾的空白，只剩「ERROR:」
    output.lines().filter(|l| l.starts_with(ERROR_PREFIX) || *l == ERROR_PREFIX.trim_end()).count()
}

fn build_command(script: &Path, args: &[PsArg]) -> String {
    let mut cmd = String::from(
        "$ProgressPreference='SilentlyContinue'; [Console]::OutputEncoding=[System.Text.Encoding]::UTF8; $global:LASTEXITCODE=0; & ",
    );
    cmd.push_str(&ps_quote(&script.to_string_lossy()));
    for a in args {
        match a {
            PsArg::Str(n, v) => cmd.push_str(&format!(" -{n} {}", ps_quote(v))),
            PsArg::Int(n, v) => cmd.push_str(&format!(" -{n} {v}")),
            PsArg::Arr(n, v) => {
                let items: Vec<String> = v.iter().map(|x| ps_quote(x)).collect();
                cmd.push_str(&format!(" -{n} @({})", items.join(",")));
            }
            PsArg::Switch(n) => cmd.push_str(&format!(" -{n}")),
        }
    }
    // 所有串流合併成文字輸出；錯誤記錄加上前綴，方便前端與模型辨識
    cmd.push_str(&format!(
        " *>&1 | ForEach-Object {{ if ($_ -is [System.Management.Automation.ErrorRecord]) {{ '{ERROR_PREFIX}' + $_.ToString() }} else {{ $_ | Out-String -Width 300 -Stream }} }}; exit $global:LASTEXITCODE"
    ));
    cmd
}

/// PowerShell 在 stderr 輸出 CLIXML 時，只取出錯誤文字
fn clean_stderr(s: &str) -> String {
    if !s.trim_start().starts_with("#< CLIXML") {
        return s.trim().to_string();
    }
    let mut out = Vec::new();
    for part in s.split("<S S=\"Error\">").skip(1) {
        if let Some(end) = part.find("</S>") {
            out.push(
                part[..end]
                    .replace("_x000D__x000A_", "\n")
                    .replace("&lt;", "<")
                    .replace("&gt;", ">")
                    .replace("&quot;", "\"")
                    .replace("&apos;", "'")
                    .replace("&amp;", "&"),
            );
        }
    }
    out.join("").trim().to_string()
}

fn powershell_exe() -> PathBuf {
    let sys = std::env::var_os("SystemRoot").map(PathBuf::from).unwrap_or_else(|| PathBuf::from(r"C:\Windows"));
    sys.join(r"System32\WindowsPowerShell\v1.0\powershell.exe")
}

pub fn run(root: &Path, script: &str, args: &[PsArg]) -> Result<RunOutput, String> {
    let path = scripts_dir(root).join(script);
    if !path.is_file() {
        return Err(format!("script not found: {}", path.display()));
    }
    let utf16: Vec<u8> = build_command(&path, args).encode_utf16().flat_map(|u| u.to_le_bytes()).collect();
    let encoded = base64::engine::general_purpose::STANDARD.encode(utf16);
    let out = Command::new(powershell_exe())
        .args(["-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-EncodedCommand", &encoded])
        // 不把這個行程的 PSModulePath 傳給 Windows PowerShell 5.1，讓它自己算預設值。
        // 從 PowerShell 7（或從它啟動的 agent、終端機）執行本程式時，繼承到的是 PS 7 的模組路徑，
        // 5.1 會先找到 PS 7 那份 Microsoft.PowerShell.Utility（裡面沒有 5.1 用指令碼定義的函式），
        // Get-FileHash 等指令就變成「找不到」：報告少了 SHA256、整理計畫找不到重複檔，腳本卻照樣結束在 0。
        // 沒有這個變數時，5.1 會自己組出預設的模組路徑（內嵌腳本只用 Windows 內建的模組）
        .env_remove("PSModulePath")
        .stdin(Stdio::null())
        .creation_flags(CREATE_NO_WINDOW)
        .output()
        .map_err(|e| format!("powershell.exe: {e}"))?;
    let mut output = String::from_utf8_lossy(&out.stdout).replace("\r\n", "\n").trim_end().to_string();
    let err = clean_stderr(&String::from_utf8_lossy(&out.stderr));
    if !err.is_empty() {
        if !output.is_empty() {
            output.push('\n');
        }
        output.push_str(ERROR_PREFIX);
        output.push_str(&err);
    }
    Ok(RunOutput { exit_code: out.status.code().unwrap_or(-1), output })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn quote_escapes_all_single_quote_variants() {
        assert_eq!(ps_quote("a'b"), "'a''b'");
        assert_eq!(ps_quote("x\u{2019}y"), "'x\u{2019}\u{2019}y'");
        assert_eq!(ps_quote("$(rm -r C:\\)"), "'$(rm -r C:\\)'");
    }

    #[test]
    fn every_skill_script_is_embedded() {
        // 新增腳本後忘了加進 FILES，桌面版執行時會找不到腳本
        let dir = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../skills/pc-cleanup/scripts/windows");
        for e in fs::read_dir(&dir).unwrap() {
            let name = e.unwrap().file_name().to_string_lossy().into_owned();
            if name.ends_with(".ps1") {
                assert!(FILES.iter().any(|(d, n, _)| *d == "scripts/windows" && *n == name), "{name} 沒有內嵌到桌面版");
            }
        }
    }

    #[test]
    fn clixml_errors_are_extracted() {
        let s = "#< CLIXML\r\n<Objs><S S=\"Error\">bad &amp; worse_x000D__x000A_</S></Objs>";
        assert_eq!(clean_stderr(s), "bad & worse");
    }

    #[test]
    fn error_lines_are_counted_by_the_wrapper_prefix() {
        assert_eq!(count_error_lines(""), 0);
        assert_eq!(count_error_lines("Plan: x.csv\n  Images    2"), 0);
        // 一般輸出剛好含 ERROR 字樣、但不是行首的標記
        assert_eq!(count_error_lines("0 ERROR: found\n  ERROR: indented\nERRORS: 3\nERROR 5\nerror: lower case\nERROR:no space"), 0);
        // 多筆錯誤夾在一般輸出之間；一筆錯誤的訊息有多行時算一筆
        assert_eq!(count_error_lines("ERROR: first\nok line\nERROR: second\n  detail of second\nERROR: "), 3);
        // 空白訊息在最後一行，結尾空白被 trim_end 去掉
        assert_eq!(count_error_lines("ok\nERROR:"), 1);
    }

    /// 真的用 Windows PowerShell 執行：腳本寫出非終止錯誤後正常結束（結束代碼 0），錯誤有被標記與計數；
    /// 用 throw 中止時（結束代碼不是 0）錯誤來自 stderr，也算一筆
    #[test]
    fn run_marks_non_terminating_errors() {
        let root = std::env::temp_dir().join(format!("pcc-scripts-test-{}", std::process::id()));
        fs::create_dir_all(scripts_dir(&root)).unwrap();
        fs::write(scripts_dir(&root).join("mixed.ps1"), "'start ERROR: not an error'\r\nWrite-Error 'one'\r\n'middle'\r\nWrite-Error \"two`nsecond line\"\r\n'end'\r\n").unwrap();
        fs::write(scripts_dir(&root).join("clean.ps1"), "'ok'\r\n").unwrap();
        fs::write(scripts_dir(&root).join("throws.ps1"), "'ok'\r\nthrow 'stop here'\r\n").unwrap();
        let (mixed, clean, throws) = (run(&root, "mixed.ps1", &[]).unwrap(), run(&root, "clean.ps1", &[]).unwrap(), run(&root, "throws.ps1", &[]).unwrap());
        let _ = fs::remove_dir_all(&root);
        assert_eq!((mixed.exit_code, count_error_lines(&mixed.output)), (0, 2), "{}", mixed.output);
        assert!(mixed.output.ends_with("end"), "{}", mixed.output);
        assert_eq!((clean.exit_code, count_error_lines(&clean.output)), (0, 0), "{}", clean.output);
        assert_ne!(throws.exit_code, 0);
        assert_eq!(count_error_lines(&throws.output), 1, "{}", throws.output);
    }
}
