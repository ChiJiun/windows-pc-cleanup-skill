# Connecting Windows PC Cleanup to AI agents

English | [繁體中文](agent-integration.zh-TW.md)

There are three ways for an agent to use this tool. Pick the first one your agent supports:

| Route | Works with | What you need |
|---|---|---|
| **Skill** (PowerShell scripts + instructions) | Claude Code | This repo, installed as a plugin |
| **MCP server** (`pc-cleanup.exe --mcp`) | Claude Desktop, Claude Code, OpenAI Codex CLI, Cursor, VS Code / GitHub Copilot, any stdio MCP client | The desktop app (`pc-cleanup.exe`) |
| **Command line** (`pc-cleanup.exe --cli`) or the PowerShell scripts | Agents without MCP that can run shell commands | The desktop app, or this repo |

In every route, **anything that changes the computer shows a Windows confirmation dialog on this PC**. The agent can only ask; a person has to click OK. See [Safety](#safety).

In the examples below, replace `C:\path\to\pc-cleanup.exe` with the real path. The desktop app shows it under **Settings → MCP**, together with a ready-to-paste JSON snippet.

## Claude Code

### Skill (plugin marketplace)

Inside Claude Code:

```
/plugin marketplace add ChiJiun/windows-pc-cleanup-skill
/plugin install windows-pc-cleanup@windows-pc-cleanup-skill
```

From a shell, the equivalent is `claude plugin marketplace add ChiJiun/windows-pc-cleanup-skill` and `claude plugin install windows-pc-cleanup@windows-pc-cleanup-skill`. The install id is `<plugin name>@<marketplace name>`; both names come from [`.claude-plugin/marketplace.json`](../.claude-plugin/marketplace.json), which `claude plugin validate .` passes. The skill then appears as `windows-pc-cleanup:windows-pc-cleanup`.

Without the marketplace, copy `skills/windows-pc-cleanup` into `%USERPROFILE%\.claude\skills\`.

Source: <https://code.claude.com/docs/en/plugin-marketplaces>, <https://code.claude.com/docs/en/plugins/marketplace-reference>

### MCP server

```powershell
claude mcp add --transport stdio --scope user windows-pc-cleanup -- "C:\path\to\pc-cleanup.exe" --mcp
```

Everything after `--` is passed to the server unchanged, so `--mcp` reaches `pc-cleanup.exe`. `--scope` is `local` (default, this project only), `project` (written to `.mcp.json` in the project), or `user` (all projects). Check it with `claude mcp list`.

For a project-scoped `.mcp.json`:

```json
{
  "mcpServers": {
    "windows-pc-cleanup": {
      "command": "C:\\path\\to\\pc-cleanup.exe",
      "args": ["--mcp"]
    }
  }
}
```

You don't need both the skill and the MCP server; the skill runs the same scripts directly.

Source: <https://code.claude.com/docs/en/mcp>

## Claude Desktop

**One-click:** in the desktop app, open **Settings → Add to Claude Desktop**. It shows a confirmation dialog, backs up `claude_desktop_config.json`, then adds the entry. Restart Claude Desktop afterwards.

**Manually:** in Claude Desktop open **Settings → Developer → Edit Config** (the file is `%APPDATA%\Claude\claude_desktop_config.json`; the Microsoft Store version keeps it inside its package folder, which the one-click button finds for you) and add:

```json
{
  "mcpServers": {
    "windows-pc-cleanup": {
      "command": "C:\\path\\to\\pc-cleanup.exe",
      "args": ["--mcp"]
    }
  }
}
```

Keep any other entries already under `mcpServers`. Quit Claude Desktop completely and start it again. Server logs are in `%APPDATA%\Claude\logs\mcp-server-windows-pc-cleanup.log`.

Source: <https://modelcontextprotocol.io/docs/develop/connect-local-servers>

## OpenAI Codex CLI

Add to `~/.codex/config.toml` (or a trusted project's `.codex/config.toml`):

```toml
[mcp_servers.windows-pc-cleanup]
command = 'C:\path\to\pc-cleanup.exe'
args = ["--mcp"]
# Codex waits 60 s per tool call by default; large scans can take several minutes
tool_timeout_sec = 900
```

Single quotes make a TOML literal string, so backslashes need no escaping. Or from a shell: `codex mcp add windows-pc-cleanup -- "C:\path\to\pc-cleanup.exe" --mcp`, then add `tool_timeout_sec` to the generated table.

Source: <https://developers.openai.com/codex/mcp> (redirects to the current Codex MCP page)

## Cursor

Create `.cursor/mcp.json` in a project, or `~/.cursor/mcp.json` for every project:

```json
{
  "mcpServers": {
    "windows-pc-cleanup": {
      "type": "stdio",
      "command": "C:\\path\\to\\pc-cleanup.exe",
      "args": ["--mcp"]
    }
  }
}
```

Source: <https://cursor.com/docs/context/mcp>

## VS Code / GitHub Copilot

`.vscode/mcp.json` in the workspace uses a top-level `servers` key:

```json
{
  "servers": {
    "windows-pc-cleanup": {
      "type": "stdio",
      "command": "C:\\path\\to\\pc-cleanup.exe",
      "args": ["--mcp"]
    }
  }
}
```

You can also run **MCP: Add Server** from the Command Palette. Current VS Code documentation calls `.vscode/mcp.json` the editor-managed format and recommends the Copilot files for new setups: a workspace-root `.mcp.json` or `~/.copilot/mcp-config.json`. Those use a top-level `mcpServers` key with the same `type`, `command` and `args` fields.

Source: <https://code.visualstudio.com/docs/agents/reference/mcp-configuration>

## Other MCP clients

Any client that can launch a **stdio** MCP server works:

- command: the full path to `pc-cleanup.exe`
- arguments: `--mcp` (optionally `--lang en` or `--lang zh-TW` for tool descriptions and messages; the default follows the app setting or the Windows display language)
- no environment variables, network access or API keys are needed

Protocol details for client authors:

- Protocol versions 2025-11-25, 2025-06-18, 2025-03-26 and 2024-11-05 (initialize handshake). An unsupported version gets the newest one in reply. Requests other than `initialize` and `ping` before `initialize` are refused. A `server/discover` probe from a newer client gets `-32601`, which tells it to fall back to `initialize`.
- Tools come from the same list as the desktop app, so new tools appear automatically. Tools that can change the computer (they take `apply`) are marked with `destructiveHint: true`.
- Tool calls run in the background; `ping` and `notifications/cancelled` are still handled while a tool runs. A cancelled call gets no reply, but a PowerShell step that has already started runs to completion.
- If the call carries `_meta.progressToken`, the server sends `notifications/progress` every 10 seconds while the tool runs. **Allow long timeouts**: `scan_large_items` and `scan_installed_apps` can take several minutes, and `health_check` from 30 seconds to a few minutes.
- stdout carries only newline-delimited JSON-RPC messages.

## Agents without MCP

### `pc-cleanup.exe --cli`

The command line mode uses the same tools as MCP and prints one JSON object to stdout. It never opens the app window.

```powershell
# List tools with their input schemas; "mutating": true means the tool can change the computer
pc-cleanup.exe --cli list-tools --lang en

# Read-only tools run right away
pc-cleanup.exe --cli scan_overview --arg top=5

# Arguments as JSON: from stdin (works in every shell), from a file, or inline
'{"minSizeMB":500}' | pc-cleanup.exe --cli scan_large_items --json -
pc-cleanup.exe --cli scan_large_items --json-file args.json
pc-cleanup.exe --cli scan_large_items --json '{"minSizeMB":500}'   # PowerShell 7.3+, cmd, Bash
```

- `--arg key=value` sets one argument; the value is read as JSON when it parses (`true`, `5`, `["D:\\"]`), otherwise as a string (handy for Windows paths). `--arg` overrides the same key from `--json`.
- Windows PowerShell 5.1 strips the double quotes inside `--json '...'` when it starts a program, so use `--json -` with a pipe, `--json-file`, or `--arg` there.
- Each run is a separate process. Tools that work inside a session (everything except `start_session`, `measure_free` and `organize_undo`) start a new session unless you pass `--session <sessionDir>` (from an earlier result) or `--session latest`. For example, `clear_folder` only accepts folders listed by `scan_cleanup_targets` **in the same session**.
- Output: `{"ok", "tool", "cancelled", "exitCode", "output", "data", "sessionDir"}`, or `{"ok": false, "error", "usage"}` for usage errors.
- Exit codes: `0` success, `1` the tool failed, `2` bad arguments, `3` the user clicked Cancel in the confirmation dialog.
- Tools that change the computer still show the confirmation dialog. There is no flag to skip it, and the command waits until someone answers.

The release build is a Windows GUI program. When an agent runs it with redirected output (the normal case) everything works. When you type it in an interactive terminal, the shell may not wait for it; pipe the output, for example `pc-cleanup.exe --cli list-tools | Out-String` in PowerShell or `... | more` in cmd.

### PowerShell scripts directly

Agents that can run PowerShell can also call the skill's scripts in `skills/windows-pc-cleanup/scripts/` directly, following [SKILL.md](../skills/windows-pc-cleanup/SKILL.md). Scripts that change files take `-Apply` and do a dry run without it. **This route has no confirmation dialog**; the skill's rule to ask before every change is enforced only by the agent following SKILL.md. Prefer `--cli` or MCP when you want the dialog.

## Safety

- **Confirmation dialog:** every call with `apply: true` (in MCP, CLI and the desktop app) shows a Windows dialog with the exact folder or plan. Cancel is the default button. The dialog says whether the request came from an MCP client or the command line. Agents cannot click it for you.
- **Scope checks** are enforced in the app, not by the agent: `clear_folder` / `clean_old_files` only accept folders from `scan_cleanup_targets`; organize plans and logs must be inside the session folder.
- **No redaction in MCP or CLI mode.** The desktop app's chat can mask user names, paths, the computer name and email addresses before sending to a cloud model. That only applies to the built-in chat. **In MCP and CLI mode, tool results (local paths, file names, program lists) are passed unchanged to the MCP client or calling program**, and from there to whatever model it uses. Choose an agent and model you trust with that data.
- Reports and logs contain local paths and file names. Review them before sharing.
