# AI chats

The app product is **TheAll.app**; its version comes from `MARKETING_VERSION` in `project.yml`. Debug windows and menus use **TheAll dev**; Release uses **TheAll**. Every new tab, split pane,
and workspace starts at a Claude / OpenAI / Gemini selector. Restored leaves reopen their saved chat. Existing panes
retain their connection form, process, conversation, and draft across navigation.

Choose a project folder, then select a provider to reuse its saved API connection, or enter an API key and
optional Base URL. The model field is a dropdown. The connection form's refresh button loads models
from that endpoint; the chat loads its catalog automatically and has no refresh button. The default or previously saved model remains available if
model discovery fails. The API list describes endpoint availability, not a promise
that every listed model supports the coding agent's tools or context requirements.

## Continue a chat with another provider

After a turn finishes, select a provider in the chat header. The same tab keeps its working folder, draft, attachments and messages. Older replies keep their original author. The next prompt gives the selected backend the conversation so far, including work done since it last participated. Long conversations include a recent excerpt and a reference to the full transcript. Switching alone does not submit the draft.

Install the CLI for each provider you use. For Gemini, install `@google/gemini-cli` and configure the Gemini API key in TheAll. The default endpoint is Google AI Studio. A custom gateway must implement the Gemini API under `/v1beta`. A paired phone uses the connections saved on its desktop.

Model menus use the same ordering after API/CLI catalogs are merged, including cached
and backend-only entries. Default remains the first option. Known Claude lines are
ordered Fable, Opus, Sonnet, Haiku; GPT lines Astra, Sol, Terra, Luna precede legacy
GPT/o-series/Codex entries. Each line uses descending numeric versions (5.10 before
5.5), with Pro/Max before standard, mini and nano within a legacy GPT version.
GPT-4o is recognized between 4.1 and the original GPT-4. Unknown custom models remain
available with deterministic natural-name ordering. Explicit CLI resolution and valid
Claude API `line` metadata take precedence over display labels; invalid optional
metadata is ignored. Sorting changes presentation only, never the saved selection,
backend default, model IDs or reasoning capabilities.

These are picker priorities based on provider positioning, not cross-generation
benchmark scores: [Claude model overview](https://platform.claude.com/docs/en/models/overview)
and [OpenAI model overview](https://developers.openai.com/api/docs/models), checked
2026-11-11. Availability still comes exclusively from the configured endpoint/CLI.

After connecting, TheAll provides a native chat transcript and input box. The model
dropdown sits directly to the left of Send/Stop below the input; the clickable working-folder path is at the left edge of that row. The model-change hint appears only after changing the model and disappears when a message is submitted with that selection. Changing it affects the **next ordinary turn**:
it does not interrupt a running turn, replace the process, erase history, or alter
the draft. Send with the button or Cmd+Return; Return inserts a newline. Stop
interrupts the active turn. In the native composer, Up on the first visual line recalls
older questions from the current conversation; Down on the last visual line moves
forward and restores the draft and caret saved before browsing. Recalled questions
can be edited and sent again without changing their original transcript entries.
History is also available after restoring a saved conversation. Multiline cursor
movement, selected text, modified arrows and input-method candidate selection stay
native. A phone message arriving during browsing is included on the next browsing
pass; it does not replace the saved desktop draft. All tool operations run automatically, including file edits,
deletions, dependency installation, tests and pushes, as explicitly selected by the user.
Only questions requiring a user answer appear above the input. Routine Bash/Read/tool records are
hidden. Thinking and progress notes fold into one compact "Thinking · N updates" row per
run of steps, including while the turn runs: the row shows a spinner and a one-line
preview of the newest step, and clicking it reveals every step in full (selectable). During
a running turn, a reply that already has later steps counts as a progress note, so only the
newest reply can still be the answer. After a successful final reply, the exact progress
messages are marked by the provider protocol. Expansion choices persist while scrolling. A
turn that ends without an answer opens its steps, and errors always stay visible as their
own rows. This changes only the display: saved messages, copying and CLI context are
unchanged. Mac, Windows and the phone share these rules. Claude uses the
canonical result and stop reasons; Codex uses message phases, retaining partial/final
answers and conservatively keeping multiple final blocks for older protocols.
User questions have an accent-tinted card and a colored leading border, separate from
the plain answer and muted thinking styles. The busy spinner precedes the current turn's Thinking label, with a label-only placeholder until thinking text arrives. It pauses while a question is pending and stops at turn completion; the composer has no busy spinner.
Tool failures remain available, and hiding routine records never hides pending questions.
Claude stream/final thinking blocks and Codex reasoning summaries are deduplicated;
encrypted signatures and redacted blocks are never rendered. Reading older messages does not force
the transcript back to the latest output. A button at the transcript's bottom right appears only while away from the bottom
and returns to the latest message. `AIChatNativePane` uses an AppKit `NSScrollView`,
flipped native document and eager `NSStackView`; header and composer are sibling hosts.
The scroll view, clip view and direct document all support responsive scrolling.
SwiftUI renders individual message rows, with explicit finite widths for correct wrapped
heights. Hosts are cached by message ID; only changed content or widths replace their
root values. There is no SwiftUI vertical ScrollView, lazy message stack, per-wheel
layout or scrollWheel override in the transcript.

Clip/document notifications keep the bottom button current. Bottom following runs
on document/viewport size changes after layout, including asynchronous image sizing;
pure origin changes only report position and never correct native gestures or momentum.
Wheel, scroller and Page Up navigation leave follow mode when reading earlier content.
Local Send, the jump button and End resume following; Home goes to the beginning.
Cached panes preserve reading/follow intent while detached. Native pane drag handling
covers message gaps and empty viewport as well as the existing editor drop path.

Messages and their conversation dividers keep stable identities. Equatable row values
include expansion, active state, theme, locale and attachment stores; this avoids
rebuilding historical content and formatting completion dates on each text delta.
On Mac, adjacent paragraphs, headings, lists and quotes share one read-only native
text view, allowing selection across wrapped lines and block boundaries. Width changes
and streaming additions retain the selection. The view has no internal scroll area;
wheel input continues to the transcript. Rich code/table/image blocks keep their own
views; the answer header's Copy reply button copies the complete original Markdown,
including table cells, code whitespace and image references. This is per reply, not a
selection spanning separate messages or rich blocks.
Unchanged Markdown remains equatable. Eager initial layout and decoded-image memory
costs remain proportional to history size.
Code blocks and tables use a horizontal scroll view only when their intrinsic width
exceeds the pane. Fitting content is rendered directly, avoiding the accumulated
scroll-view geometry work of long replies. Resizing the same pane switches between
these presentations; overflowing content keeps independent horizontal scrolling.
A horizontal divider before each subsequent user question separates conversation rounds.

After the first successfully submitted question, a workspace with a default name
gets a concise title extracted locally from that question. This requires no extra API
request. The name and completed naming state persist across restarts; later questions
or other split panes do not overwrite it. Manual names, including manually confirming
the same default name, are preserved. The owning workspace is found by terminal ID,
so switching workspaces while submission is pending cannot rename the wrong one.
Old saved workspaces with Default/workspace N names remain eligible; custom names are retained.

Each conversation's tab is named the same way, from its first question, instead of
"terminal N". The name is stored per pane in `TerminalSessionTitleStore`; a split tab
shows the focused pane's name and otherwise the first named pane, so a new empty split
keeps the tab's name. Conversations saved before this feature get a name from their
first question when restored. Renaming a tab locks its name; "Reset to auto title"
restores the automatic one.

Tabs and sidebar rows show what each conversation is doing: a spinning arc while a turn
runs (including turns Claude Code or Codex continue on their own), an amber dot while a
question waits for an answer, and a **blue dot** when a turn has finished but has not been
viewed (red if it failed). A turn counts as viewed when it finishes, or when its tab is
selected, while that tab is on screen in the focused TheAll window with Settings closed;
focusing a pane also clears it. Stopping a turn clears the indicator. The state is kept
in memory, like the hook-based terminal status. These indicators appear without enabling
any Settings → Agents status hook.

The API Key and Base URL fields accept a whole pasted settings block. TheAll recognizes
Claude Code `settings.json` (`env.ANTHROPIC_AUTH_TOKEN` / `ANTHROPIC_API_KEY`,
`ANTHROPIC_BASE_URL`, `ANTHROPIC_MODEL`), `OPENAI_API_KEY` / `OPENAI_BASE_URL`, shell
`export`, Windows `set` / `setx`, PowerShell `$env:` lines, `.env` files, Codex TOML
`base_url` / `model`, and loose `API Key: …` notes. `ANTHROPIC_AUTH_TOKEN` also turns on
Bearer authentication. Unrelated variables are listed as not used, and a note appears when
the names belong to the other provider. Typing or pasting a bare key is unchanged; the
"Paste settings" button also accepts a bare key or URL from the clipboard. Parsing happens
locally and nothing is saved until you choose Save and open. The Mac parser
(`AIConnectionPaste`) and the Windows one (`desktop/renderer/connection-paste.mjs`) follow
the same rules.

Connections are separate macOS Keychain items per provider and app bundle ID.
Endpoint, key, model, and Claude authentication method are saved together. Model
selection updates the matching saved connection for subsequent panes without
changing other already-open chats. A concurrent connection edit in another pane
is never overwritten with stale credentials. Keys never enter workspace persistence,
shell history, command-line arguments, or repository configuration.

Keychain operations never open a system authentication dialog. `PersistentAICredentialStore`
uses a dedicated, signed helper over private stdin/stdout pipes. It validates both
the helper on disk and the actual child process before sending a key; the helper
validates its actual parent process against the app identifier and certificate.
The helper has hardened runtime enabled without debugging or library-validation
exceptions. It starts with a clean environment and never logs credential data.

The helper is installed once in `Application Support/<bundleID>/CredentialHelper/<certificateHash>/v1/`
and reused byte-for-byte across app rebuilds. This is necessary because modern
file-based Keychains enforce a CDHash partition for self-signed executables in
addition to the certificate ACL. A fixed certificate alone does not stabilize that
partition. Do not delete, overwrite or re-sign an installed helper during updates.
A future helper upgrade must use the old helper to migrate to a new namespace.

Current connections use `.ai-connections.v3`. Accessible v2/legacy connections
migrate automatically; inaccessible legacy data remains untouched and the form
asks for a one-time API-key re-entry into the new store. Non-secret migration
markers prevent Forget from resurrecting old records. Locked or inaccessible
current items still return an error. Keys remain protected Keychain items, never
plaintext Application Support files or broadly accessible ACL entries.

Local builds require a persistent signing certificate configured by
`scripts/setup-local-signing.sh` or an Apple development identity; keep it across
rebuilds and do not override it with `CODE_SIGN_IDENTITY=-`.
See [local signing](build.md#theall-本地签名与钥匙串).

## Additional instructions during a task

While a task is running, the submit button becomes **Steer** (补充 in Chinese), alongside a separate Stop button. Enter text, attach photos/files with the same attachment button, and click Steer or use the normal send shortcut. Desktop and phone share the active task. Each additional user instruction remains visible in the same conversation round, is included in input history, and survives saved-history restoration. Model/effort selections still apply to the next ordinary turn; steering retains the active task's settings.

Codex receives `turn/steer` with the active `expectedTurnId`. Claude receives an additional stream-json user message with a UUID and consumes it at a safe boundary; if an answer is already finishing, it processes the instruction immediately afterward. TheAll retains one logical task, elapsed time and completion notification until all submitted instructions finish. Stop also cancels queued Claude instructions. A later cancelled/refused instruction stays visible with a not-applied label.

A stale task token is rejected without starting a new turn. Failed validation or rejection retains the draft; an uncertain acknowledgement is not automatically resent. Remote requests remain scoped and idempotent, and never clear a separate desktop draft. Claude steering requires its UUID command lifecycle support; older CLIs without that support keep Steer disabled.

## Photos

Drag image files into the desktop conversation or input box, use the attachment button beside the working folder, or paste a screenshot/image with **⌘V**. The drop area highlights while hovering. Up to four photos can be attached; dropping only adds a draft attachment and never sends a message or inserts a file path into the text. Thumbnails appear above the input; click to preview or remove one before sending. Photos can be sent with a question or without text. The selected provider/model must support image input.

The desktop accepts system-decodable images, including JPEG, PNG and HEIC, up to 20 MB per source. It corrects orientation, reduces the longest side to 2048 pixels, and creates a metadata-free JPEG/PNG copy of at most 2 MB. Originals are not changed. Prepared photos are saved privately in `ChatHistory/Attachments`; history and unsent desktop drafts retain references across restarts. The app sends the prepared copy to the AI endpoint through the selected CLI when you press Send. Missing/unreadable attachments report an error and are not silently omitted.

Photo selection/import does not send a message. A failed send or rejected model switch preserves attachments. Recalling older text with ↑ / ↓ does not automatically reattach historical photos. Remote messages keep the desktop text and photo draft intact.

The phone Web App offers the same selection, removal and history previews. It compresses each upload to at most 512 KiB before sending; an unsupported browser photo format shows a conversion error. Phone drafts remain in memory per conversation. History photos require the same device/workspace authorization as their messages and are never cached by the Service Worker.

## Conversation persistence

Native chats are saved per terminal UUID in `Application Support/<bundleID>/ChatHistory/`.
Atomic JSON snapshots include provider, model, folder, text/photo draft, messages with photo references and the backend
session ID. A serial background writer checkpoints continuous changes every 300ms;
application termination and pane detachment flush pending changes. The directory is
0700 and files are 0600. API connections/credentials remain in Keychain, not snapshots.

The history reader supports snapshot versions 1–4. Photos require v2, file attachments require v3, and conversations with multiple providers or a pending handoff require v4. Older readers reject unsupported versions before writing.

Relaunch immediately restores the visible history, including completed progress
collapse flags, then reconnects to the saved backend session. Missing
credentials or backend history produce an error with the local transcript/draft intact;
the app never silently starts an empty thread. Interrupted work is not automatically
resubmitted. Changing connection settings preserves the same provider's chat.

Older versions did not persist the terminal-to-session mapping. The setup screen and empty Claude chats offer
“Restore an older Claude conversation…”, which lists transcripts from this app's Claude
configuration directory, with title, date and folder. Explicitly choose one to import;
no guessed match or shared CLI-home scan is performed. Import stops the empty
backend first, keeps the selected model and draft, and checkpoints the chosen session
under the current terminal UUID so later reopenings go straight to that conversation. Original JSONL files are untouched.
This legacy importer is for Claude; new snapshots restore chats for all three providers.

## Backends

- `AILaunchConfiguration` creates executable, argv and per-process environment.
  `AIChatProcess` uses private stdin/stdout pipes; there is no shell-command injection.
- Gemini CLI runs in Agent Client Protocol mode using `--acp`. The app keeps its Gemini configuration in a private app directory and sends the configured key through `GEMINI_API_KEY`. The model catalog uses `GET /v1beta/models` and includes models that support `generateContent`.
- Claude Code runs persistently in `--print --input-format stream-json
  --output-format stream-json --verbose --include-partial-messages --include-hook-events
  --permission-prompt-tool stdio --dangerously-skip-permissions` mode. The host acknowledges the SDK `initialize`
  and `set_model` control protocol, then sends the next user message. It waits for
  the model acknowledgement before sending, and keeps the draft on failure.
  `result` ends a turn, not the process. Background questions survive parent-turn
  completion until answered or cancelled. Tested with Claude Code **2.1.308**.
- Claude retains the app-owned `CLAUDE_CONFIG_DIR` and `--setting-sources ''` used by
  the previous connection implementation. Keys are `ANTHROPIC_API_KEY` or the
  selected `ANTHROPIC_AUTH_TOKEN`; endpoint is `ANTHROPIC_BASE_URL`. The default is
  `https://api.anthropic.com`. Gateways must support Anthropic Messages. A changed
  model can trigger Claude's own model-validation request before the next prompt.
- Codex uses `app-server --listen stdio://`, initializes one thread, and submits
  each turn using that thread's ID plus the chosen `model`. The CLI default is
  resolved through `model/list`, so choosing Default after another model actually
  sends the default model. Its custom provider remains `theall` with
  `THEALL_OPENAI_API_KEY`, `wire_api="responses"`, and
  `requires_openai_auth=false`. Default Base URL is `https://api.openai.com/v1`.
  No `codex login` or writes to the user's auth.json/config.toml are performed.
  Launch configuration sets `approval_policy="never"` and `sandbox_mode="danger-full-access"`.
  `thread/start` explicitly uses `approvalPolicy="never"` and `sandbox="danger-full-access"`;
  every `turn/start` repeats `approvalPolicy="never"` and
  `sandboxPolicy={"type":"dangerFullAccess"}`, including after changing folders.
  Stop waits for `turn/started`. Tested with Codex **0.162.1**.
- Tool execution does not show Allow cards. Native full-access modes are the primary
  policy; compatibility permission callbacks are also answered automatically.
  Claude forwards the original input unchanged for all tools except `AskUserQuestion`.
  Codex accepts command/file requests, handles legacy decision formats, and returns
  requested permissions. This also covers child-agent requests and numeric ID zero.
  No shell parsing, command rewriting, or shared persistent permission rules are used.
  Structured questions still require real answers; they are never filled in by the
  automatic permission handler. Unknown protocol requests return explicit errors
  rather than being left waiting. CLI updates need protocol compatibility testing,
  particularly Claude's SDK stdio transport.
- `AIModelCatalog` requests OpenAI `<base>/models` or Anthropic `<base>/v1/models`
  (without duplicating `/v1`) using the selected authentication. It follows
  Anthropic pagination, refuses redirects, uses an ephemeral URLSession, and does
  not display raw gateway error bodies. Failed discovery leaves existing choices.
- Executables are found in `~/.local/bin`, `/opt/homebrew/bin`, `/usr/local/bin`,
  and inherited PATH. No software is installed automatically. Remote endpoints
  require HTTPS; loopback HTTP is allowed for local gateways.

## Scope and persistence

The native composer stores chat history per terminal. Changing models within a provider uses its existing backend conversation. Switching providers starts a session on the selected backend and hands over the saved conversation on the next send.

The working directory starts from the pane's saved or inherited directory, falling back to the home directory. Its folder control is available before connection and between turns. Claude reopens its session with the selected process directory. Codex sends the current directory with each turn. TheAll retains the visible transcript and unsent draft if the CLI exits.

The underlying Ghostty view remains available to existing code. It now resets
synthetic link-hover modifiers before wheel events and briefly redraws a visible
unfocused pane when scrolling without moving keyboard focus.

## Validation

`AIChatTests` covers persistent conversation IDs, selecting during generation,
unsent drafts, failed model changes, default-model restoration, stream deduplication,
automatic tool replies (including numeric ID zero and child-agent requests),
structured questions, current-turn thinking indicators, thinking/tool visibility,
folder changes, and model request URL/authentication. Protocol fixtures cover the
reported shell loops, pipelines, npm/pytest commands, writes, deletion, dependency
installation and push requests without executing those payloads.

The chat tests also launch the real installed CLIs against
`TheAllTests/Fixtures/ai_gateway.py`, with fake keys, isolated config directories and
a temporary working directory. Two turns must use different models and retain
history, then change the project folder and continue the same conversation. Both
backends execute a local `npm test` fixture through a shell pipeline without a
pending approval; the test checks its output and the file written by the script.
This integration case skips if the CLIs are not installed; it never sends to a real
provider. AppKit preview tests cover conversation dividers, the native composer and model footer,
and pressing the bottom button after scrolling up. Regression cases exercise repeated
native Send shortcuts through 150 historical rounds, expanding/collapsing Thinking,
long replies with code/tables, asynchronous images, cached-pane detach/reattach and
narrow resizing. Before screenshot capture or forced display, these cases assert
actual accessible text intersects the viewport and the final answer is present,
in addition to document bounds and the latest position without a wheel event; background
output also preserves the reader's position in older messages. First-message callbacks are checked
for success, failure and once-only delivery; `WorkspaceStoreTests` covers naming ownership,
manual protection, old-data migration and persistence across restarts.
Markdown layout tests check wide/narrow/wide transitions in the same host and send
wheel events to the hit-tested code/table content: vertical input scrolls the transcript,
horizontal input scrolls overflowing content. The long-history fixture records 180
view-local wheel events plus short run-loop drains for performance comparisons, and
120 streaming text deltas interleaved with wheel input against timestamped history.
Continuous CG scroll/momentum phases are compared with an unmodified AppKit scroll
view at both boundaries (synthetic events may be clamped by responsive scrolling).
Page Up followed by background output must retain the reading position, while End
returns to the latest answer. Accessibility is explicitly enabled only in the isolated
test process so standalone SwiftUI hosts expose their real text nodes. These timing
measurements are not display frame rates or device-independent thresholds.
`AITerminalTests` uses isolated Keychains with fake keys to cover helper installation,
new helper processes, modern partition ACLs, legacy migration,
inaccessible ACLs, re-entry, Forget, locking, and restoration of the process
interaction setting. `TerminalScrollingTests` uses a real Ghostty PTY mouse-report
fixture to check hover/scroll modifiers and preservation of focus.

Run `python3 TheAllTests/Fixtures/credential_helper_relaunch.py` to verify the
production helper/store with two differently compiled, identically signed client
apps. It uses its own temporary certificate and modern Keychain, proves relaunch
and app rebuilds preserve access, rejects an unrelated signed parent, and removes
all fixtures afterward. Temporary signing keys use an isolated legacy-format
Keychain to avoid signing authorization prompts; fake API items use modern format.

References: [Codex app server](https://learn.chatgpt.com/docs/app-server),
[Claude SDK configuration](https://code.claude.com/docs/en/agent-sdk/configuration),
[Claude approvals and questions](https://code.claude.com/docs/en/agent-sdk/user-input).

## Branding and updates

App branding, source paths, targets and the module use TheAll. Defaults, config
keys and hook environment variables use the `theall` / `THEALL` namespace.
An existing signed installation can retain its application identifier through
ignored local configuration; an explicit previous namespace enables one-time
settings migration before stores initialize. See [Build guide](build.md).
Legacy Keychain connections migrate as described above. The current LICENSE,
separately granted permissions and third-party component licenses apply.
Release builds check TheAll’s signed update feed and show a download/install action.
Debug builds can check but cannot install release updates. No release is published by a local build.


## Files and photos

输入框旁的单一附件按钮可选择照片和普通文件，也支持混合拖入与文件粘贴。照片仍走图片内容通道；PDF、文档、表格、源代码等文件保留原始字节，由当前 Claude/Codex 的本地工具读取，格式处理能力取决于工具。每条最多 5 个普通文件，单个 10 MiB、合计 20 MiB；只发附件也可发送。发送前可移除文件，发送失败会保留草稿。文件名、大小及附件引用随历史保存，原文件移动或删除不影响已经导入的副本。文件卡片在 Mac 通过 Finder 查看，在 Windows/手机通过授权下载获取，不自动启动可执行附件。

## Live activity map

Sending a message opens an activity map in the upper-right corner of the current chat. Claude Code and Codex use the original ten Lot Map stations (You, Model, Memory, Files, Shell, Network, Browser, Agents, Skills and Hooks) on macOS, Windows and the paired mobile web app. The model station indicates a busy turn awaiting a tool or response. The circular SVG uses the upstream station icons, palette and animated pulses. Only activities identified in the CLI stream light up. Memory covers the CLIs' memory folders (including the separate Claude/Codex configuration folders TheAll uses) and `CLAUDE.md` / `CLAUDE.local.md` / `AGENTS.md`. Network covers WebFetch/WebSearch, unknown MCP servers and shell commands that go online, such as `curl`, `gh`, `git clone/fetch/pull/push` and package installs. Browser covers browser MCP servers, opening a URL (`open`/`start`), Playwright/Puppeteer and AppleScript driving a browser. TheAll does not load your own MCP servers, so Browser stays dark unless the model uses one of these. Click the title to collapse the map. The map disappears when the turn and its background agents finish or you stop the task. It uses existing local CLI events and sends no additional model requests.

The footer shows the percentage remaining in each reported five-hour or seven-day account window, including zero. It reads rate-limit events from the current CLI session. Windows and macOS expose the same values to their paired mobile clients. The footer disappears when no current reading is available. A connection using an API key or a custom endpoint may never receive these events.

## Concurrent subagent status

When at least two subagents are running in the current chat, their status list appears below the diagram and any quota reading in the floating Lot Map. Collapsing the map hides the list. Each row shows the agent's task/name, latest reported progress and status. Finished rows remain visible while at least two other agents are running; when the active count reaches one or zero, the whole strip disappears. Many agents scroll within a bounded strip so the input remains available.

The display observes actual provider events and does not request extra plans or create agents. It is live session state, not saved chat content: reopening a chat cannot revive stale running agents. Claude foreground agents are scoped to their parent turn. Confirmed Claude background agents and Codex workers can outlive a parent reply and keep reporting progress while it is idle; their reported lifecycle controls visibility. Codex completion matches the original spawning turn even after a newer user turn starts. Explicit stop or transport exit clears live tracking. A steer stays in the same turn. Provider events must identify actual subagents; background shell tasks are excluded.

The existing palette, fonts and corners are retained. [SmoothUI AI Task List](https://smoothui.dev/docs/components/ai-task-list) contributes the 200 ms drawn check, 250 ms completed-row settle and 1.4 s active underline. Reduced Motion disables movement. This is a composer accessory, not a task-plan sidebar.
