# The Codex provider

The `codex` provider runs the Codex CLI in an Emacs terminal.
This document describes how Emacs starts Codex, and how it sends prompts to Codex.

- Code: `claude-code-ide-codex.el`.
- Tests: `tests/claude-code-ide-codex-tests.el`, and `tests/claude-code-ide-codex-resume-tests.el` for the resume list.
- The provider interface: [providers.md](providers.md).
- Verified with Codex 0.164.0.

## Commands

| Command | What it does |
|---|---|
| `claude-code-ide-codex` | Starts a new Codex conversation in the current project. |
| `claude-code-ide-codex-continue` | Continues the most recent Codex conversation (`codex resume --last`). |
| `claude-code-ide-codex-resume` | Resumes a saved conversation that you choose in a list in Emacs (`codex resume -- ID`). `claude-code-ide-resume` does the same when Codex is the current provider. See "Resume" below. |

- A project can run Codex instances and Claude Code instances at the same time.
- Each instance has its own buffer, provider, conversation ID, and MCP session.
- The buffer name starts with `codex`, for example `*codex[app]*`.
- A start spec with `:provider 'codex` starts Codex from Lisp.

## Resume

There are four ways to start Codex:

| Way | Command | Conversation |
|---|---|---|
| New | `claude-code-ide-codex` | A new conversation. |
| Continue | `claude-code-ide-codex-continue` | The most recent conversation of the folder (`--last`). |
| Resume from the list | `claude-code-ide-codex-resume` | The conversation that you choose, by its ID. |
| Codex picker | The entry "Codex picker..." of the list | The conversation that you choose in the terminal. |

**The list.** `claude-code-ide-codex-resume` reads a choice with `completing-read`.

- Each line has the title, the time of the last change, the folder, and the native ID. The newest conversation comes first.
- The list has the conversations of the current project folder and its subfolders. (The Codex picker, in contrast, has those of the working folder of Codex.)
- With a prefix argument (`C-u`), or with the entry "All folders...", the list has the conversations of all folders.
- The entry "Codex picker..." opens the picker of the Codex CLI in the project (`codex resume`).
- You can also paste a native ID (a UUID, in any case) or a conversation name.
  - A name is a thread name of `session_index.jsonl`. When several conversations have the name, paste the ID.
  - An ID or a name that has no saved rollout, or whose rollout has another ID in its session record, gives an error.
- When the newest files have no conversation of the project, the prompt says "none of this project in the newest 200", and the list has only the two entries.

**Where the list comes from.** Only the files of the Codex home (`claude-code-ide-codex-home`) that the package reads already:

- The newest `claude-code-ide-codex-resume-list-limit` rollout files of `sessions/`, by modification time. Of each one, only the first 256 KiB are read, for the `session_meta` record (`claude-code-ide-transcript-codex-meta`): the ID, the folder (`cwd`), and the source. A file whose first record does not end there is left out.
- Only conversations that a person had: the source `cli` or `vscode`, or no source. Runs of `codex exec` and of subagents are left out, as the Codex picker leaves them out without `--include-non-interactive`. A pasted ID still finds them.
- The title: the last thread name in `session_index.jsonl` (an empty name removes it), else the first prompt of the conversation in `history.jsonl`. `history.jsonl` is read only when a conversation of the list has no name.
- Archived conversations are not in `sessions/`, so they are not in the list.
- An older conversation is not in the list. Paste its ID or name.

**The start.** The choice resumes by its native ID, so the instance knows the ID from the start: the registry, the status buffer, and a handover can use it at once.

- The instance starts in the saved folder of the conversation (its `cwd`).
- When that folder is not the current project folder (also a subfolder), the command asks first.
- When the folder no longer exists, the command gives an error and starts nothing.
- When `CODEX_HOME` is relative, Codex in another folder reads another home. Then the command gives an error and starts nothing.
- The command asks for an instance name as `claude-code-ide-codex` does: with `C-u`, or when the folder has instances.
- The start goes through `claude-code-ide-control-resume` with `:interactive t`. So a conversation that a live instance of this Emacs runs is refused, with the instance in the message.

**The Codex picker needs rows.** In a window of 7 rows, the picker of `codex resume` shows its header and its key help, but no conversation. This happens in the last of several side windows. A start of the picker therefore makes its window at least `claude-code-ide-codex-picker-min-rows` rows tall, as far as the frame allows. The picker also filters by folder: Tab, then Left or Right selects `All`.

## Options

| Option | Default | Meaning |
|---|---|---|
| `claude-code-ide-codex-cli-path` | `"codex"` | The Codex program. |
| `claude-code-ide-codex-extra-flags` | `""` | More flags for every Codex launch, for example `"--model gpt-5.6-terra"`. |
| `claude-code-ide-codex-remove-openai-api-key` | `t` | Removes `OPENAI_API_KEY` from the Codex environment, so that Codex uses the `codex login` subscription. |
| `claude-code-ide-codex-no-alt-screen` | `t` | Passes `--no-alt-screen`, so that the buffer keeps the earlier output. |
| `claude-code-ide-codex-skip-update-check` | `t` | Passes `-c check_for_update_on_startup=false`. The update dialog selects "Update now" by default. |
| `claude-code-ide-codex-config-read-timeout` | `5` | Seconds that a launch waits for the shell environment policy of the user. |
| `claude-code-ide-codex-queue-timeout` | `30` | Seconds after which a `codex queue` command is stopped. |
| `claude-code-ide-codex-resume-list-limit` | `200` | The most rollout files that the resume list reads, newest first. |
| `claude-code-ide-codex-picker-min-rows` | `15` | The fewest rows of the window of a start of the Codex picker. |

- **Codex never gets Claude Code flags.** It does not use `claude-code-ide-cli-extra-flags`, and it does not use the extra flags of a start spec. The start fills those from `claude-code-ide-cli-extra-flags`, and the registry restore adds `--name` and `--model`.
- **The model** of a Codex descriptor comes from `--model` or `-m` in `claude-code-ide-codex-extra-flags`, else it is `unknown`.

Codex also uses these options of the package:

- `claude-code-ide-system-prompt`: it goes into the developer instructions.
- `claude-code-ide-mcp-allowed-tools`: it selects the MCP tools that need no approval.

## Command lines

Each command has these parts, in this order:

1. The program and the subcommand: `codex`, `codex resume`, `codex resume --last`, or `codex fork`.
2. `--no-daemon`. With the shared daemon, the conversation continues after its buffer is killed.
3. `--no-alt-screen`, when `claude-code-ide-codex-no-alt-screen` is on.
4. `-c check_for_update_on_startup=false`, when `claude-code-ide-codex-skip-update-check` is on.
5. `-c developer_instructions="..."`.
6. The status hook arguments, from `claude-code-ide-codex-status-hook-args` (the `codex-status` part). They are added only when that function is defined and the descriptor has its launch generation, and only when the hooks are confirmed as trusted. Before the spawn, that function settles the trust: an interactive start offers it once (see [status-events.md](status-events.md), "The trust at each start").
7. `claude-code-ide-codex-extra-flags`, as they are.
8. The caller's ARGS, shell-quoted.
9. The MCP arguments (see below). They come after the flags, so that they win over a `-c` of the same key in the flags.
10. `--`, then the positional words: the conversation ID and the first prompt.

The `--` makes sure that no option takes the prompt as its value, and that a prompt such as "help" is not a subcommand.

| Operation | Spec | Command |
|---|---|---|
| `launch` | no resume | `codex <options> [-- PROMPT]` |
| `resume` | `resume-id` | `codex resume <options> -- ID [PROMPT]` |
| `resume` | `continue` | `codex resume --last <options>` |
| `resume` | `resume` (picker) | `codex resume <options>` |
| `fork` | `resume-id` | `codex fork <options> -- ID [PROMPT]` |

- With `--last` or the picker, a prompt gives a `user-error`. The error says why: Codex reads the prompt as a session ID.
- `fork` without a `resume-id` signals an error.
- `fork` sets the native ID of the descriptor to `unknown`. The fork gets its own ID at its first `SessionStart`.

Example (the instructions are shortened):

```
codex --no-daemon --no-alt-screen -c check_for_update_on_startup=false
  -c 'developer_instructions="IMPORTANT: Connected to Emacs ..."'
  -c 'mcp_servers.emacs_tools.url="http://127.0.0.1:40001/mcp/claude-proj-..."'
  -c 'mcp_servers.emacs_tools.env_http_headers={"X-Emacs-MCP-Token"="CCI_MCP_HEADER_X_EMACS_MCP_TOKEN_29C0A240"}'
  -c 'shell_environment_policy.exclude=["CCI_MCP_HEADER_X_EMACS_MCP_TOKEN_29C0A240"]'
  -c 'mcp_servers.emacs_tools.default_tools_approval_mode="prompt"'
  -c 'mcp_servers.emacs_tools.tools.claude-code-ide-mcp-project-info.approval_mode="approve"'
```

## Developer instructions

- The text is the Emacs prompt that Claude Code gets in `--append-system-prompt`, then a blank line and `claude-code-ide-system-prompt`.
- `developer_instructions` adds a developer message. Codex keeps its own instructions.
- The value is a TOML basic string. `\`, `"`, and control characters are escaped (`\\`, `\"`, `\n`, `\t`, `\uXXXX`).
- **Why the quoting matters:** Codex reads a value that is not valid TOML as a raw string. An unescaped quote changes the text without an error.

## MCP

The `mcp-setup` operation translates the config of `claude-code-ide-mcp-server-get-config` to `-c` arguments. The config is read after its advice runs, so a header that an advice adds stays.

| Config of the package | Codex argument |
|---|---|
| `url` | `mcp_servers.emacs_tools.url` |
| Each header NAME | `mcp_servers.emacs_tools.env_http_headers` maps NAME to a variable |
| The header variables | `shell_environment_policy.exclude`, with the user's own list |

- **Header values are not in the argument list.** `ps` shows the argument list to all local users. Each value goes in a variable of the terminal environment.
- **Variable names:** `CCI_MCP_HEADER_<NAME>_<HASH>`. NAME is the header name in capitals, with `_` for each other character. HASH is the first 8 hex digits of the SHA-1 of the header name, so that `X-Auth-Token` and `X_Auth_Token` get two variables.
- **The model's shell commands do not get the variables,** because `shell_environment_policy.exclude` lists them.
- **No MCP server** (`claude-code-ide-enable-mcp-server` off): no MCP arguments.
- The server key is `emacs_tools`. Codex names the tools `mcp__emacs_tools__<tool>` in hook events.

### The user's exclude list

A `-c shell_environment_policy.exclude=[...]` replaces the exclude list of the Codex config. (Verified with a test `CODEX_HOME`: the config list `["CCI_USER_SECRET"]` became `["CCI_X"]`.) So the launch passes the union:

1. It reads the effective list with the `config/read` call of `codex app-server`, in the project folder, with the `-c` words of `claude-code-ide-codex-extra-flags`. This includes the project config layers. It only reads.
2. It passes the user's names, then the new variables.

When the list cannot be read, the launch puts no header in a variable:

- The cases: `codex app-server` fails, has an error reply, or does not reply within `claude-code-ide-codex-config-read-timeout`. Also when the flags select a profile (`-p` or `--profile`), because `codex app-server` takes no profile.
- The header values then go in `mcp_servers.emacs_tools.http_headers`, in the argument list.
- The coordinator credential (`X-Emacs-MCP-Coordinator`) never goes in the argument list. A coordinator that launches this way gets no coordinator tools, and the warning says so.
- Emacs shows a warning at each launch that does this.
- A launch without headers does not read the config.

### Approvals

**Fail closed:** `default_tools_approval_mode="prompt"`. A tool that no rule approves, or that appears after the launch, asks for an approval.

Each approved tool gets `tools.<tool>.approval_mode="approve"`:

| `claude-code-ide-mcp-allowed-tools` | Approved tools |
|---|---|
| `auto` (default) | The result of `claude-code-ide-mcp-server-get-tool-names`, after its advice. The advice of `rp-emacs-mcp` removes `emacs_eval`. |
| A list or a string | The tools that it names. The `mcp__emacs-tools__` prefix is optional. |
| `nil` | None. |

- Only registered tools are approved.
- A tool whose name a dotted key cannot hold (a character other than letters, digits, `_`, and `-`) is not approved, so it asks.

## Environment

The terminal environment gets these entries in front of the Emacs environment:

- `OPENAI_API_KEY` without a value (removed), when `claude-code-ide-codex-remove-openai-api-key` is on.
- `CODEX_THREAD_ID`, `CODEX_SESSION_ID`, and `CODEX_TOOL_CALL_ID`, removed. Codex sets them for a nested session. Without the removal, a Codex that Emacs starts from inside a Codex shell looks nested, and the hook script drops each of its events.
- The header variables of the MCP config.
- The entries of `claude-code-ide-codex-status-hook-env` (the `codex-status` part), when that function is defined and the descriptor has its launch generation.

The provider never sets a credential. The Codex commands that Emacs runs itself (`codex --version`, `codex queue`, `codex app-server`) get the same removals.

## Prompts

`submit-prompt` runs, in the background:

```
codex queue --thread=<native-id> --message=<text>
```

- Each option and its value are one word, so that a text such as `- fix` or `--help` is not read as an option.
- It never types into the terminal. A typed Return steers a running turn, and in a dialog it approves the selected option.
- Codex delivers the text when the conversation is idle: at once, after the running turn, or after the dialog.
- When no Codex process runs, Codex keeps the text and delivers it at the next resume.
- **Emacs does not wait for the command.** The result comes at once: `(:status queued :thread ID :outcome pending :message-id unknown :exit nil)`.
- When the command ends, the same list changes:
  - `:outcome queued`, with `:message-id`.
  - `:outcome failed`, with the `:exit` code.
  - `:outcome timeout`, after `claude-code-ide-codex-queue-timeout`. Emacs stops the command.
- Then `claude-code-ide-codex-queue-functions` run with the instance and the result.
- The control inbox listens on that hook. After `:outcome failed`, the prompt waits in the inbox again (reason `send-failed`), and a later try sends it. The wait doubles after each failure. After `claude-code-ide-control--max-send-failures` failures, the prompt is `rejected` (docs/api-control.md). After `timeout`, it waits for its acknowledgement.
- The result is nil when the command cannot start, or when the instance has no native ID yet. A message in the echo area gives the reason.
- The acknowledgement of delivery is the `UserPromptSubmit` hook event with the same text.

## Native ID

- A resume knows the conversation ID at the start.
- A new conversation and a fork get their ID from the `session_id` field of the `SessionStart` hook event.
- **Codex sends `SessionStart` only at the first prompt,** also for a resume. Until then, `native-id` is `unknown`, and `submit-prompt` cannot queue a text.
  - So the first prompt of a new conversation goes on the command line (the spec's prompt), or you type it in the terminal.
- Each current `SessionStart` with a session ID sets the ID. So after `/new` in the terminal, prompts go to the new conversation.
- Events of an earlier launch generation are dropped. The hook script drops the events of nested sessions.
- The listener is `claude-code-ide-codex--note-session-start`, on `claude-code-ide-event-functions`. The property `:codex-native-id-generation` holds the generation of the last ID.

## Events

`map-event` uses `claude-code-ide-codex-events-map-event` (the Codex event adapter of `codex-status`) when that function is defined. Else it uses this table:

| Codex event | Common event |
|---|---|
| `SessionStart` | `session-start` |
| `SessionEnd` | `session-end` |
| `UserPromptSubmit` | `prompt-submit` |
| `PreToolUse` | `tool-start` |
| `PostToolUse` | `tool-end` |
| `PermissionRequest` | `approval-request` |
| `Stop` | `turn-end` |
| `Interrupt` | `interrupt` |
| `SubagentStart` | `subagent-start` |
| `SubagentStop` | `subagent-end` |
| `PostModelRequest` with `status: "failed"` | `turn-failed` |
| Other events | `other` |

## Dialogs

`(claude-code-ide-codex-screen-dialog BUFFER)` returns the kind of the dialog that the terminal screen shows, or nil:

| Kind | Text on the screen |
|---|---|
| `folder-trust` | "Trust this folder?", "Trust and continue", "Your trust decision will be saved" |
| `hooks-review` | "Hooks need review", "Trust all and continue", "Continue without trusting" |
| `update` | "Update now", "Skip until next version" |
| `approval` | "Allow the ... MCP server to run tool", "Yes, proceed", "Yes, just this once", "No, and tell Codex what to do differently", or the tail of the MCP dialog: the selected choice "› N. Allow  Run the tool", then the control line "option N/M \| enter to submit" within 300 characters |
| `other` | A line "› 1. ..." and another numbered line |

- The screen is the last lines of the buffer: as many lines as the terminal has. That is the size from eat or ghostel when the backend gives it, else the height that the windows of a display give the terminal (the smallest by default, after `window-adjust-process-window-size-function`), else 50. Only a window of a frame on a display counts, visible or not (`claude-code-ide-codex-screen-window`); a window of the initial frame of a daemon does not.
- A reply that lists "1. Allow Run the tool" is no dialog: it has neither the marker "›" nor the control line.
- An eat buffer that no window shows keeps only the tail of the MCP approval dialog. The tail pattern finds it. See docs/status-events.md, "A screen read without the dialog".
- The text is matched with the line breaks removed, because a narrow terminal wraps the dialog.
- The function reads text only. It never sends keys. You answer each dialog yourself.
- Text of the model that quotes a dialog option can give a false match.

## Exit messages

| Exit code | Message |
|---|---|
| 127 | "Codex CLI not found (exit 127). Ensure '<program>' is in your PATH ..." |
| 126 | "Codex CLI '<program>' was found but is not executable (exit 126) ..." |
| Other | "Codex ('<program>') exited with error code N" |

## Capabilities

`detect`, `launch`, `resume`, `fork`, `submit-prompt`, `stop`, `native-id`, `map-event`, `mcp-setup`, `transcript`, and `exit-message`.

- `stop` is `claude-code-ide--claude-stop`. With `claude-code-ide-keep-stopped-buffers` and the process file, it ends Codex softly: SIGHUP from timers, as for the source of a handover. When Codex exits, a read-only copy of the buffer stays, with all the output. When the stop job ends, or after `claude-code-ide-process-stop-timeout` plus one second (6 s by default), and Codex still runs, the stop kills the buffer after a copy. Without the option or the process file, the stop kills the buffer at once. With `--no-daemon`, the buffer kill ends Codex and its child processes.
- `transcript` gives the rollout file of the native ID (`claude-code-ide-codex-rollout-file`), the title from `session_index.jsonl`, and the model of the rollout. See [providers.md](providers.md), "The transcript operation".
- No `status-events` yet. The status hooks come from the `codex-status` part.
- No IDE protocol: Codex uses no WebSocket connection, no lock file, and no `openDiff`.

## Known limits

- **A launch with MCP headers waits** for `codex app-server` (0.3 to 1.3 s on this machine).
- **Folder trust:** Codex asks for it one time for each new repository root. Emacs never answers it.

## Hook trust at the start

- Codex runs the status hooks only after the user trusts them. The user does not need to remember a command: the first interactive Codex start asks.
- The Codex commands (`claude-code-ide-codex`, `-continue`, `-resume`) and the generic start commands pass `called-interactively-p` to the start; it becomes the `interactive` slot of the start spec. The launch, resume, and fork operations pass the slot to `claude-code-ide-codex-status-hook-args`. A start from Lisp, the restore at Emacs start, or a coordinator never asks, and gets hooks only when the cache says that they are trusted.
- `M-x claude-code-ide-restore-sessions` asks at most one time, through `claude-code-ide-codex-prepare-trust`.
- After the start of Emacs, Emacs checks the trust once by itself, and asks once when the hooks are not trusted (`claude-code-ide-codex-events-trust-at-load`, default `ask`; `never` turns it off). So a coordinator start that later gets `hooks-not-trusted` is rare. The check waits for the first frame of a daemon and for a free minibuffer. It does nothing in batch Emacs, without a Codex CLI, or with the status tracking off. A reload asks no second time.
- After a no, the instance runs without status, and no start asks again in this Emacs. `M-x claude-code-ide-codex-trust-hooks` trusts the hooks later.
- The rules and the cache are in [status-events.md](status-events.md), section "Hook trust".
