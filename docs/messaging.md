# Messages between agent sessions (issue #49)

This document gives the diagnosis of the reported Claude Code (CC) messaging regression and the design for mixed CC and Codex orchestration.

- Issue: rpeck/claude-code-ide.el#49. Follow-up to #4 and #41.
- The delivery engine: the control inbox of [api-control.md](api-control.md).
- The agent tools: the mailbox of [mailbox.md](mailbox.md).
- States: [session-schema.md](session-schema.md) and [status-events.md](status-events.md).

Status: phase 1 implemented (C1, C3a, C4, C2a). Phase 2 waits for the live test.

## Diagnosis

### Facts (checked on 2026-12-12, Claude Code 2.1.331)

- **The package never had a SendMessage path.**
  - `git log -S SendMessage --all` finds no commit.
  - No file of the package names `SendMessage`, a peer socket, or `CLAUDE_CODE_MESSAGING_SOCKET`.
- **"SendMessage over a local socket" (issue #41) is the native peer messaging of Claude Code.**
  - The CLI tools are `ListAgents` and `SendMessage`.
  - Each CC process has a socket `/tmp/cc-socks/<pid>.sock` (mode 0600) and a key file `~/.claude/sessions/<pid>.<hash>.key`.
  - `~/.claude/sessions/<pid>.json` has `peerProtocol: 1`, `peerFeatures`, `messagingSocketPath`, `name`, `nameSource`, and `status`.
  - The CLI gives a session the variables `CLAUDE_CODE_MESSAGING_SOCKET` and `CLAUDE_CODE_MESSAGING_TOKEN`.
  - No CLI subcommand sends a message. The protocol has no public documentation.
- **Native messaging works in sessions that the package starts.**
  - A CC session that the package started (ghostel, `--session-id`, `--settings` with hooks, `--mcp-config`) had the messaging variables, and `ListAgents` listed 21 peers.
  - The package sets no variable and no flag that turns the feature off. It adds `CLAUDE_CODE_SSE_PORT`, `TERM_PROGRAM`, `FORCE_CODE_TERMINAL`, and as an option `CLAUDE_CODE_NO_FLICKER`, and removes the names of `claude-code-ide-cli-environment-unset` (`claude-code-ide.el:2303`). None of them is a messaging variable.
- **The package paths to a CC receiver type into the terminal.**
  - `claude-code-ide-control-submit` → the provider `submit-prompt` → `claude-code-ide--claude-submit-prompt` → `claude-code-ide--terminal-submit`.
  - The mailbox tool `claude-code-ide-send-message` uses that path.
  - Codex receivers use `codex queue` (`claude-code-ide-codex--submit-prompt`).
- **The package tool texts compete with SendMessage.**
  - `claude-code-ide-send-message` says "Send a message to another agent session of this Emacs". It does not say that a CC receiver has a native path.
  - `claude-code-ide-list-peers` gives instance IDs only. A CC agent cannot map a peer to its native name.

### Hypotheses (not proven)

- **H1, the routing gap (most likely).** After the Codex work, a CC coordinator uses the package tools (`submit-prompt`, `send-message`) for all peers, also for CC peers. So CC-to-CC messages go through the terminal and the inbox state rules, not through SendMessage. The terminal path is slower and queues on a guessed state.
- **H2, held messages.** SendMessage holds a message for the approval of the receiver's user when the two sessions run in different permission modes. A coordinator in another mode than its workers sees messages that do not arrive. Not checked.
- **H3, a name that changes.** SendMessage addresses a session by its name. During the diagnosis, the name of the checked session went back two times to an old title for some seconds (`custom-title` records in its transcript). The package writes no title. The cause is not known. A send by name in that window can fail.

The live test of the CC-only regression check (below) tests H1 and H2.

## Decisions (user, 2026-12-12)

| Topic | Decision | Rejected |
|---|---|---|
| CC to CC | The package points CC agents to native SendMessage. `list-peers` gives the native address of each CC peer, and the tool texts say to use SendMessage for a CC peer. The package path still works as a fallback. | Refuse CC to CC in the package tools; no change. |
| Codex to CC | The control inbox and the terminal submit, behind the provider operation `submit-prompt`. | Emacs speaks the internal CC peer protocol: undocumented, it reads the key files of other sessions, and each CLI release can break it. |
| Process | This document, the council of three voices, then TDD in phased PRs. | |

## The four routes

| Route | Sender uses | Transport | Delivery rules |
|---|---|---|---|
| CC → CC | SendMessage (native) | CC peer socket | The CLI: drains at the next tool round of the receiver, also while it is busy. |
| CC → Codex | `claude-code-ide-send-message` | Control inbox → `codex queue` | The state rules of the inbox; Codex delivers when the thread is idle. |
| Codex → CC | `claude-code-ide-send-message` | Control inbox → terminal submit | The state rules of the inbox; only a confirmed idle state sends. |
| Codex → Codex | `claude-code-ide-send-message` | Control inbox → `codex queue` | As CC → Codex. |

- **One common operation:** `claude-code-ide-control-submit`. The mailbox tool (instance scope) and the coordinator tool `submit-prompt` (coordinator scope) both call it. This document adds no router.
- **The native route stays outside the package.** The package only tells the agent the address. It cannot see the state of a native message.
- **A coordinator** of either provider uses the mailbox tools for messages, and the coordinator tools (`launch`, `stop`, `list-instances`) for the lifecycle.

## The council (2026-12-12)

Three voices: GPT (gpt-6-astra, PAL), Gemini (gemini-3.7-flash, PAL), and an EGM design reviewer. Each voice gave "approve with changes".

| Topic | GPT | Gemini | EGM | Result |
|---|---|---|---|---|
| C1 and C4 first | Yes | Yes | Yes | **Phase 1.** |
| C1: show a native name only when it is a safe address | Match the session identity | — | Unique name; real CLI PID | **Phase 1**, with both checks. |
| C1: the key `route` | Keep | Keep | Cut | **Keep** (2 of 3). |
| C2: screen check and grace time | Defer | Cut | Keep, smaller, framed records only | **Phase 2**, after the live test. |
| C2: guessed question for Codex | Deliver, only a guessed text question | Deliver | Deliver framed records only | **Phase 1:** deliver mailbox records only. |
| C3: write into `done/` records | Defer | Cut | Cut | **Cut.** |
| C3: `in_reply_to` | A reply token that the sender knows | In the frame only | `message_id` in the result and the frame | **Phase 1:** `message_id` plus `in_reply_to` in the frame. |
| Mailbox mode default | Off | Off | Off | **Off.** |
| `formerNames` | No | No | No | **No.** |

## Phase 1 (this PR)

### C1. Native addresses for CC peers

- `claude-code-ide-list-peers` adds three keys to each peer:
  - `native_id`: the native conversation ID (`:native-id` of `list-instances`), or `unknown`.
  - `native_name`: the name that SendMessage takes, or null.
  - `route`: `sendmessage` or `mailbox`.
- **`native_name` is set only when all of these are true:**
  1. The peer and the caller are CC instances.
  2. The CLI of the peer is in one snapshot of the live CLI sessions on this host (`claude-code-ide-session-registry--live-cli-sessions`), found by the PID of `claude-code-ide-session-registry--session-pid`. That PID prefers the CLI PID from `ide_connected` over the terminal PID.
  3. The `sessionId` of that CLI session is the native ID of the peer.
  4. The name is not blank.
  5. No other session in the snapshot has the same name. ListAgents also lists sessions outside this Emacs.
- All checks read the one snapshot, so a rename between two reads cannot make another session the match (review finding).
- **Considered and left out:** a check of `nameSource` (`user`). The name flip of H3 happened to a name that the user set too, so the check does not make the name stable.
- **The address form:** the SendMessage tool text (Claude Code 2.1.331) says that a bare name that matches one live session delivers directly. Phase 2 still checks it live.
- **`route`** is `sendmessage` when `native_name` is set, else `mailbox`.
- The name is read at each call, so a `/rename` shows at once. The package never stores it.
- **The tool texts:**
  - `list-peers`: for a peer with the route `sendmessage`, use your SendMessage tool with `native_name`; for the other peers, use `claude-code-ide-send-message`.
  - `send-message`: a Claude Code session prefers SendMessage for a peer with the route `sendmessage`. This tool also works for it.
- The mailbox still accepts CC to CC messages. The fallback stays.

### C3a. Message IDs and replies

- The mailbox result gets the key `message_id`: the `request_id` of the caller, or the ID that the mailbox made. It is the last part of the record key.
- The frame shows the `message_id` of the message, and how to reply: call `claude-code-ide-send-message` with `to` (the sender ID) and `in_reply_to` (the `message_id`).
- A `rejected` result has no `message_id`: no message exists.
- A new optional argument `in_reply_to`:
  - It must be valid for `claude-code-ide-control-valid-id-p`; else the reason is `invalid-in-reply-to`.
  - The frame shows it in a line of its own.
  - The mailbox records nothing more. The reply itself is the acknowledgement that the sender sees.
- **`delivered` is not "read".** It means that the CLI of the receiver started a turn with the text. The documentation says so.

| Issue word | Result and reason |
|---|---|
| queued | `queued`, `sent_at` null |
| submitted | `queued`, `awaiting-acknowledgement` |
| consumed | `delivered` (a `prompt-submit` hook had the text) |
| uncertain | `unacknowledged` (sent once, never sent again) |
| acknowledged | A reply with `in_reply_to` arrives as a message |

### C4. The coordinator submit outside the MCP request

- `claude-code-ide-control--mcp-submit` calls `claude-code-ide-control-submit` with `:defer t`, as the mailbox does.
- **Except with `queue` `never`** (review finding). `never` means "send now or reject". A deferred record can find the instance busy at the timer, and would then stay queued. So `never` still sends inside the request, as before.
- So a coordinator tool call never runs the terminal send and `sit-for` inside the process filter of the HTTP server.
- **Changed result:** to an idle instance with nothing pending, the tool returns `queued` with the reason `deferred`, not `delivered`. The tool text and api-control.md say so. `claude-code-ide-review.el` calls `claude-code-ide-control-submit` directly and does not change.

### C2a. A guessed question of a Codex receiver

- Today a guessed `waiting-for-user/question` queues every prompt until an event comes.
- **Phase 1:** a provider in `claude-code-ide-control-guess-safe-providers` (Codex) gets a mailbox record (key `mailbox:`) in that state. `codex queue` delivers only at idle.
- Other records (coordinator prompts, review results) still wait: they have no frame, and the agent could read them as the answer of the user.
- A Claude Code receiver does not change in phase 1.

## Phase 2 (after the live test)

1. Run the live test of the CC → CC leg and the Codex → CC leg. Record:
   - which value SendMessage accepts as `to` (name, session ID);
   - the CLI `status` in `~/.claude/sessions/<pid>.json` while a dialog is open;
   - whether different permission modes hold a message (H2).
2. Then decide C2 for Claude Code:
   - A guessed idle (`Interrupted` or `Interrupted?`; both set the guess) sends a mailbox record when the CLI `status` is `idle` and the last lines of the terminal show an empty input box, on two runs of the retry timer.
   - The input box must be empty, so that the text never joins a draft of the user.
   - A guessed question of Claude Code: no voice agreed. The user decides.

## Delivery in each state (acceptance criterion 3)

| Receiver state | CC receiver | Codex receiver |
|---|---|---|
| idle (from a hook) | Send at once (deferred by one timer). | Send through `codex queue`. |
| working | Queue; send after `turn-end`. | Queue; send after `turn-end`. |
| compacting | Working: compaction runs inside a turn, the phase stays (`claude-code-ide-session-status.el:770`). Queue. | Working. Queue. |
| waiting-for-user (approval, dialog, AskUserQuestion; from a hook) | Queue. Never send into it. | Queue. |
| guessed idle (`Interrupted`, `Interrupted?`) | Queue (`guessed-idle`). Phase 2. | Send: guess-safe. |
| guessed question (reply ends with a question) | Queue. Phase 2. | Phase 1: send mailbox records; queue the others. |
| failed, stopped | Reject, or queue with `:queue t` (the mailbox uses it). | The same. |

## Test plan

TDD: each test fails first.

| Acceptance criterion | Existing tests | New tests |
|---|---|---|
| Diagnosis | — | This document. |
| Four routes | Mailbox tests for CC and Codex receivers with fake providers. | Phase 2 live test: the CC → CC leg (SendMessage, `<cross-session-message` in the transcript) and the Codex → CC leg. |
| States | Control tests of each state rule. | C2a: a guessed question of a Codex receiver sends a mailbox record and keeps a coordinator record queued. |
| Duplicates, ordering, retries, restart, generation, handover | Control, mailbox and handover tests. | — |
| Multi-line and Unicode | Mailbox clean text tests; the live multi-line test (not run yet). | A Unicode text (CJK, emoji, combining marks) keeps its hash through the frame. |
| Receipts | — | C3a: `message_id` with and without `request_id`; `in_reply_to` in the frame; an invalid `in_reply_to`. |
| CC-only regression | — | C1: `native_name` and `route` with a fixture CLI session: the match, another session ID, a blank name, a name that two sessions share, a Codex caller, a Codex peer. |
| Coordinator submit | Control tool tests. | C4: the tool returns `deferred` for an idle instance, and a timer sends. |

## Out of scope

- Emacs as a sender over the CC peer socket (rejected above).
- A second queue or router.
- Receipt fields written into the records of another inbox.
- Changes to models, global permissions, review rules, or the UI.
