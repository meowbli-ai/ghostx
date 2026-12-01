# ghostx

Restore the exact coding-agent session in every terminal after a reboot.

Ghostx is a small configuration integration, not a terminal multiplexer and
not a daily-use CLI. It connects terminal persistence with Codex session
identity through two adapters:

- Ghostty restores windows, tabs, splits, working directories, and stable
  terminal-surface UUIDs.
- Rex restores sessions, windows, panes, and shell working directories, while
  its zsh adapter wraps the `codex` command in each Rex shell.
- Codex lifecycle hooks expose the exact session UUID on session start and on
  the next prompt in an already-running session.
- zsh starts the relevant one-shot restore helper when a restored terminal
  process opens its shells.

Ghostty and Rex use different stable identities. Ghostty uses a surface UUID.
Rex uses a session UUID plus a window and block UUID. Codex supplies the root
thread UUID. Ghostx stores the appropriate relationship in a local state file.

```text
Ghostty surface UUID ───────┐
                           ├─ local Ghostx state ── reboot / relaunch
Codex session UUID ────────┘                 │
                                            └─ Ghostty restores surface
                                               └─ codex resume <UUID>

Rex session/window/block UUID ─┐
                               ├─ local Ghostx state ── Rex server restore
Codex session UUID ────────────┘                 │
                                                 └─ Rex starts a shell
                                                    └─ wrapper restores Codex
```

## Status

The adapter set is intentionally narrow:

- macOS
- Ghostty 1.3 or newer, or a local Rex server
- Codex CLI hooks
- zsh

Ghostx requires no additional daemon or network service. Session bindings are
local files. The Rex adapter reads Codex rollout metadata to verify the ID.

### Rex recovery

Start Codex as usual in a local Rex zsh after installing Ghostx. New login
shells pick up the integration automatically. The wrapper is the zsh function
defined in `runtime/shell/ghostx.zsh`. It is enabled only when
`TERM_PROGRAM=rex`, so Ghostty's normal Codex command is unaffected.

For a tracked Rex invocation, that function records the Rex session/block,
launch mode, cwd, and Codex UUID before executing the real `codex` binary. It
also starts `runtime/shell/rex-title.lua`, which watches the foreground Codex
title when `codex agents` switches conversations. The Perl helper at
`runtime/libexec/rex-codex-state` validates the live Rex pane and writes
`${XDG_STATE_HOME:-~/.local/state}/ghostx/rex-state.json`.

To enable an existing idle Rex shell for its next Codex invocation, source
`~/.local/share/ghostx/runtime/shell/ghostx.zsh` (under `$XDG_DATA_HOME` if
configured).

| Launch | What opens when Rex restarts |
| --- | --- |
| `codex agents` | The agent command center. Select a conversation there. |
| `codex resume UUID` | The conversation named on the command line, if its local rollout still exists. |
| `codex --no-daemon`, optionally with `resume` or `fork` | The exact thread once its foreground hook has reported the ID. Until then, the command center opens. |
| `codex`, `codex resume` (picker), or `codex fork UUID` with a shared daemon | The command center. The background daemon serves several panes, and its hooks cannot establish which thread this pane is displaying. |

Rex restores the layout. On its first prompt, each top-level login zsh checks
its block and session IDs, local host, server instance, working directory, and
Codex home. A matching invocation from the preceding server opens in that
shell once. Closing Codex back to the shell marks the invocation finished, so
it stays closed. A closed Rex pane stays closed too.

The integration tracks the simple commands above, including the
`--no-daemon` flag. For tracked Rex invocations it asks Codex to display the
current root thread ID in the terminal title. Ghostx listens for that title and
stores the exact selected rollout after checking the live Codex PID. A later
`codex agents` restore opens that selected conversation directly. If the title
is unavailable, ambiguous, or its rollout has been removed, recovery opens the
agent command center so you can choose safely. Custom aliases, shell functions,
profiles, remote endpoints, and other CLI options keep their existing behavior.
Trust Ghostx in Codex's `/hooks` if prompted to enable exact thread updates in
embedded mode.

Rex displays the first 29 characters of the selected thread ID followed by
`...`. This makes same-directory conversations distinguishable without putting
the full ID in the title. Existing Codex processes only get the title setting
when they are started through the integration again. An idle Rex shell can load
the current wrapper with `source ~/.local/share/ghostx/runtime/shell/ghostx.zsh`.

Rex state lives in `${XDG_STATE_HOME:-~/.local/state}/ghostx/rex-state.json`.
From a Rex terminal, inspect saved entries with the read-only preview:

```sh
"${XDG_DATA_HOME:-$HOME/.local/share}/ghostx/runtime/libexec/rex-restore-preview"
```

Add `--json` for structured output. The preview checks the connected local
server, live pane identity, process, working directory, and whether a Codex
rollout file exists. `manual-resume` means an apparently idle shell and a
matching rollout exist and the shell is in the recorded directory; it **does
not prove the shell's prompt is empty**.
Inspect the named pane before manually entering the shown command. A rollout
file's presence does not guarantee Codex can resume it. Other statuses explain
why a mapping cannot be suggested; no commands are sent to panes.

The preview also shows clean exits, missing panes, and older experimental
records. Only shell-tracked invocations or explicitly adopted live commands
qualify for automatic recovery. Session history, in-flight processes, and
permission settings remain under Codex's control.

If Codex panes were already running before the Rex adapter was loaded, adopt
them without sending input to any pane:

```sh
"${XDG_DATA_HOME:-$HOME/.local/share}/ghostx/runtime/libexec/reconcile-rex-codex"
```

The reconciliation command only records panes whose current Rex process is a
foreground Codex owned by the current user. Explicit `codex resume UUID`
commands keep their verified UUID. Other panes are recorded as `agents`
fallbacks unless their title identifies one unambiguous local rollout. Old
active records for panes that are no longer live are marked inactive.

## Install

Clone the repository and run:

```sh
./install.sh
```

The installer is idempotent and preserves existing configuration. It:

1. Copies the runtime integration to
   `${XDG_DATA_HOME:-~/.local/share}/ghostx/runtime`.
2. Appends a marked `window-save-state = always` block to the Ghostty config.
3. Appends Ghostx `SessionStart` and `UserPromptSubmit` groups to
   `~/.codex/hooks.json` without replacing existing hooks.
4. Adds one marked source block to `~/.zshrc`.
5. Installs the Rex wrapper, title observer, state helper, restore preview, and
   live-pane reconciliation command alongside the Ghostty helpers.
6. Removes obsolete title-probe helpers from earlier Ghostx installations.

The installer does not download or start a daemon. It copies the wrapper and
helpers from this checkout into the local runtime directory, then updates the
marked shell and Codex hook blocks. The wrapper is used only by Rex zsh shells.

After the first install, open `/hooks` once and trust the Ghostx hooks if they
are pending review. In Ghostty, new and resumed Codex sessions bind at `SessionStart`.
Sessions that were already running bind progressively on their next prompt.
No `exec zsh`, new chat, or resume cycle is required.

Ghostty binding is deliberately best-effort. If Ghostty is not focused, its working
directory does not match, or AppleScript is temporarily unavailable, the hook
exits successfully and retries on the next prompt. It has a shorter internal
deadline than Codex's hook timeout, so a failed save must not block a prompt.
If that deadline interrupts a write after its lock is created, later hooks
automatically reclaim the stale lock and resume progressive saves.

On the next Ghostty relaunch, restored surfaces automatically receive their
exact `codex resume <UUID>` command. Ghostx disables Codex's startup update
check for these automatic resume commands only. Otherwise, choosing **Update
now** exits before Codex processes the session UUID and leaves the terminal at
the shell prompt. Normal manual Codex launches still check for updates, and
`codex update` remains available at any time.

Ghostx restores all valid root sessions by default. To avoid restoring too many
terminals on a machine with a long-lived state file, set
`GHOSTX_MAX_RESTORE_SESSIONS` to a positive number such as `32`; set it to `0`
for explicit unlimited restore. Session ids without their own Codex rollout
file, including parent ids from subagents, are skipped automatically.

Before sending each resume command, Ghostx activates Ghostty and focuses the
matching terminal through Ghostty's native scripting API. This makes windows
restored in an app-hidden or minimized state visible again without requiring
macOS Accessibility access. Saved window size, position, tabs, and splits stay
under Ghostty's native restoration.

A Mac reboot is not required for an end-to-end check. After the desired
sessions have each received at least one prompt, save active terminal work,
fully quit Ghostty, and reopen it. Quitting Ghostty terminates the processes in
its surfaces.

Closing every window is not the same as quitting the application. For a strict
test, record the process ID before quitting:

```sh
pgrep -x ghostty
```

After Quit, the command should return no process. Reopening Ghostty should
produce a new process ID. Ghostx performs restoration once for that new Ghostty
process.

## How binding works

On a normal start or prompt, the Codex hook asks Ghostty for its focused
terminal and accepts it only when Ghostty's reported working directory matches
the hook's current working directory. It never changes the terminal title.
During restoration, Ghostx injects the known surface UUID into the exact
`codex resume` command, so restored sessions do not depend on focus. The
Ghostty mapping is stored at:

```text
${XDG_STATE_HOME:-~/.local/state}/ghostx/state.json
```

The Rex mapping is stored separately at:

```text
${XDG_STATE_HOME:-~/.local/state}/ghostx/rex-state.json
```

The restore helper runs once per Ghostty application process, keyed by that
process's PID. A global startup lock also prevents several restored shells from
running the replay concurrently. It waits for the restored surface list to
settle, then targets only surface UUIDs that exist in both the live Ghostty
application and the state file. Ghostx does not recreate
a surface that Ghostty itself did not restore, because the same missing surface
can also mean that the user intentionally closed it.

macOS asks for Automation permission the first time the hook controls Ghostty.

Ghostx versions before the focused-terminal implementation briefly used
terminal-title probes. Upgrading removes those helpers and prevents further
title changes. A title already left behind by an older version may remain until
the shell or terminal resets it; Ghostx cannot reconstruct the previous title.

## Uninstall

```sh
./uninstall.sh
```

Uninstall removes only marked Ghostx configuration and the Ghostx hook group.
It does not delete state by default. Remove the state explicitly if desired:

```sh
rm -r "${XDG_STATE_HOME:-$HOME/.local/state}/ghostx"
```

## Configuration snippets

The generated integration is based on the readable snippets in [`config/`](config/).
They are provided for people who prefer manual installation.

## Design boundary

Ghostx restores identity and startup intent. It cannot resurrect an operating
system process, in-flight command output, or unsaved application memory.
Workspace files and Codex transcripts remain owned by their original tools.

Future terminal, agent, and shell support should stay adapter-shaped:

```text
adapters/
  terminals/ghostty
  agents/codex
  shells/zsh
```

An optional diagnostics command may be useful later, but the automatic path
must remain configuration-first.

## Development

Run the isolated tests on macOS:

```sh
./tests/test.sh
sh tests/rex-e2e.sh
```

The Rex check requires `rex`, `codex`, `jq`, a C compiler, and macOS. It starts
a separate server on a temporary Unix socket with its own state directory and
stops only that server.
It prints the retained artifact directory, including the before/after server
identity, restored layout, process observations, and recovery previews. It uses
a temporary Codex home and an offline provider for a real TUI/hook check; it
does not test the graphical app's update flow or make an API conversation.

The tests use temporary homes and a mock AppleScript runner. They do not type
into live terminals or modify real user configuration.
