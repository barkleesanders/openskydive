# OpenSkydive — CUAStream

Streaming computer use for macOS, on a local loop. CUAStream gives an agent that already drives
the Mac with real CGEvents three things: a continuously streaming screen capture with a
"has the UI settled?" check, a small text command adapter, and a guard that stops the run on
Esc×2 or hands control back the moment a human touches the keyboard or mouse.

Governing spec: [`SPEC.md`](SPEC.md). License: [MIT](LICENSE).

## Install

```bash
curl -fsSL https://raw.githubusercontent.com/barkleesanders/openskydive/main/install.sh | bash
```

This clones the repo to `~/.local/share/openskydive`, builds with SwiftPM, installs
`~/Applications/CUAStream.app` and the `~/.local/bin/cuastream` CLI, and runs `cuastream doctor`.
Requirements: macOS 14+, the Xcode command line tools (Swift, git), and
[cliclick](https://github.com/BlueM/cliclick) (installed with Homebrew if it is missing and
`brew` is available).

The build is signed ad-hoc by default. That works, but macOS ties Screen Recording and
Accessibility grants to the signature, so an ad-hoc build has to be granted again after every
rebuild. For grants that survive rebuilds, sign with your own identity:

```bash
curl -fsSL https://raw.githubusercontent.com/barkleesanders/openskydive/main/install.sh | SIGN_ID="Developer ID Application: Your Name (TEAMID)" bash
```

On first run `doctor` reports the two missing grants (exit 6) and prints the System Settings pane
and app path for each. Add `CUAStream.app` under **Screen & System Audio Recording** and
**Accessibility**, then run `cuastream doctor` again.

From a clone: `make test`, `make install` (same `SIGN_ID` variable).

## How it works

- **Streaming capture.** ScreenCaptureKit streams a display or window (default 12 fps) into a
  JPEG frame ring in the run directory (`latest.jpg`, `frames.jsonl`). Each frame gets a luma
  diff against the previous one. The UI counts as **settled** when the diff stays under the
  threshold (default 0.002) for a quiet window (default 400 ms). `cuastream frame --wait-settled
  MS` blocks until then, so the agent reads coordinates from a screen that has stopped moving
  instead of from a screenshot taken mid-animation. `--record FILE` adds an H.264 MP4.
- **Command adapter.** `cuastream do <command>` takes one text command (`move`, `click`, `drag`,
  `scroll`, `key`, `key_hold`, `text`, symbolic hotkeys, `wait_settled`, `inspect`, …) and runs
  it through a `cua`-compatible CLI and cliclick. Every invocation runs inside its own intent
  window logged to the run directory, and `do` refuses (exit 8, nothing posted) once the run is
  no longer live. `cuastream commands` prints the vocabulary.
- **Listen-only event tap.** The guard is a session-level CGEventTap that only listens. The
  WindowServer never waits on it, so it cannot delay or drop input. Input the adapter posted
  (marked events, or unmarked events inside an intent window) passes as the agent's. Anything
  else is a human.
- **Deferred STOP / TAKEOVER.** Esc×2 (≤700 ms apart) stops the run; foreign input takes it over.
  The state flip in `control.json` happens on the tap thread immediately, so the next `do` is
  refused at once. The heavier side effects (releasing every held key and button, hiding the
  `● CUASTREAM LIVE` indicator, stopping capture) run *after* the triggering event has been
  delivered. The human's click or keystroke that caused the takeover always reaches the app.
- **Lost-release self-repair.** If the mouse button is still down 60 ms after a click, double
  click, right click or drag returned success, the adapter posts the missing marked release
  (bounded retries, always reported in the step log). This works around mouse-ups lost in the
  WindowServer while capture is running.
- **Doctor positive controls.** `cuastream doctor` runs inside the app's own identity and passes
  only on real evidence: a 1 s capture that returns non-blank frames, an Esc×2 self-test that
  fires STOP, and a probe mouse event that fires TAKEOVER *and* is seen downstream by a second
  listen-only tap.

### The `cua` CLI and the bundled shim

The adapter shells out to a `cua` command-line tool (real CGEvents via cliclick, plus an
Accessibility tree export). It looks for `$CUASTREAM_CUA`, then `~/.local/bin/cua`, then the
bundled shim `CUAStream.app/Contents/Helpers/cua-compat` ([`compat/cua`](compat/cua)). The shim
implements the subcommands the adapter calls on top of cliclick: every click is a global HID
click, and `scroll` and `inspect`'s AX tree are not implemented (exit 4). `doctor` warns when the
shim is in use. **The measured results below were taken with a full `cua` CLI, not the shim.**

## Measured results

Scope: one test machine (an Apple silicon Mac), 2026-12-18 and 2026-12-19, the build at commit
"guard: never drop input" signed with a team certificate, adapter driving a full `cua` CLI. The
test target was a local slide-transition page in a dedicated browser window. These are the
numbers from that run, not a benchmark.

- **Unit tests: 59/59 pass** (`make test`): 53 existing tests plus 6 regression tests for the
  tap disposition (`Tests/CUAStreamCoreTests/TapDispositionTests.swift`). Re-run on this public
  tree before publishing: 59/59.
- **Adapter click: PASS.** `cuastream do click … --global` on the page's Next button moved the
  page from state A to SLIDING at +0.15 s and to B at +1.75 s; the guard logged both events as
  the adapter's and the run stayed live.
- **Foreign click** (a click posted from outside the adapter while a run is live):

  | foreign input | page received the click | run flipped to `taken_over` within 1 s |
  |---|---|---|
  | posted at the session tap point (passes through the guard) | **5/5** | **5/5** (+48 … +72 ms) |
  | cliclick at the HID level | 5/11 | 5/11 (+54 … +92 ms when the click arrived) |
  | cliclick at the HID level, **cuastream not running** (control) | 2/6 | n/a |

- **Keyboard: 6/6.** Three keys posted at the session tap point and three with `cliclick t:x`:
  every keystroke reached the page and every one flipped the run to `taken_over`.
- **Across every trial in which the input reached the session level, nothing was dropped:**
  16/16 mouse trials and 6/6 keyboard trials were delivered to the page and took the run over.
- **Doctor:** GREEN (exit 0) on the signed build, including the pass-through control
  (`delivered=1`). A re-check the next day gave 1 NOT GREEN (exit 6, the Esc×2 self-test saw
  nothing) followed by 2 GREEN; that self-test posts at the HID level and went through the
  stalled tap described below.

### Known environmental issue on the test machine

The HID-level cliclick losses above happen **upstream of CUAStream**. The test machine runs the
[paneru](https://github.com/karinushka/paneru) window manager, whose filtering HID-level event
tap was intermittently stalled during testing (measured average latency 14.5 ms and 876 ms, and
at times disabled by the WindowServer). In every failed trial, a listen-only observer at the HID
head saw the mouse down/up and an observer at the session tail saw nothing; CUAStream's guard
sits downstream of that point. The same losses occurred with CUAStream not running (2/6 in the
control row). In every passing trial the session tail saw the click and the page fired. This is
a property of that machine's configuration, not something CUAStream fixes; on it, HID-level
synthetic clicks and the doctor's Esc×2 self-test can fail intermittently.

## Compared with OpenAI's computer use

Structural differences only; no performance comparison was run.

| | CUAStream | OpenAI computer use |
|---|---|---|
| Where it runs | Entirely on your Mac. Capture, adapter and guard are local processes; CUAStream itself makes no network calls. | A tool in OpenAI's API ([docs](https://developers.openai.com/api/docs/guides/tools-computer-use)): each step is an API request to OpenAI, and your harness executes the returned actions. |
| Metering | None. No per-action accounting, no plan gating, no usage windows. | Billed and rate-limited as OpenAI API usage. |
| Policy layer | None in the driver. No action review, no target lists, no approval gates. | Vendor-side: calls can carry `pending_safety_checks` that the integration must acknowledge before the actions run. |
| Stop / takeover | Your rules, on your machine: Esc×2 stops, any human input takes over, held inputs are released. Data tables (`hotkeys.json`, `guard.json`) change behaviour without a rebuild. | Whatever the integrating application implements. |

CUAStream is not a model. Pair it with whatever agent you already run; the agent reads frames
from the run directory and issues `cuastream do` commands.

## CLI

```
cuastream start [--display N | --window ID] [--fps N] [--record FILE] [--run-dir DIR] [--threshold X] [--quiet-ms N]
cuastream frame [--out PATH] [--wait-settled MS]
cuastream do <command> [args...]
cuastream status | stop [--keep] | doctor [--json] | commands
```

Exit codes: `0` ok · `1` settle timeout · `2` usage/internal · `3` another run is live · `6` TCC
grant missing · `8` run not live (`do` refused, nothing posted). For `do`, other non-zero codes
come from the `cua` CLI; its own 8 is remapped to 9 so that 8 always means "not live".

Run directory: `~/Library/Application Support/cuastream/run-<id>/` with `control.json`,
`status.json`, `held.json`, `frames/`, `latest.jpg`, `latest.json`, `frames.jsonl`,
`intents.jsonl`, `actions.jsonl`, `guard.jsonl` and `daemon.log`. One run at a time. `stop`
deletes the frame ring unless `--keep` is given.

Data tables (no rebuild needed):

- `~/Library/Application Support/cuastream/hotkeys.json` is merged over the built-in symbolic
  hotkey table: `{"name": {"description": "…", "steps": [["hotkey","cmd+space"]], "pause_ms": 150}}`.
- `~/Library/Application Support/cuastream/guard.json`:
  `{"ignore_pointer_sources": ["VoiceOver"]}` lists processes whose synthetic pointer *motion* the
  guard ignores (their keys and buttons still count as foreign).
- `CUASTREAM_TEXT_PACE_MS=40` types `text` one key per `cua` call with that gap.

**Attribution limit.** A foreign event that lands inside a ~100 ms adapter posting window can be
attributed to the adapter; the next foreign event outside a window takes over (SPEC §5).
**Secure input:** while a password field has focus, `status.json` reports
`guard_degraded: secure_input` and Esc×2 may not register (an OS limit).

## Layout

| Path | What |
|---|---|
| `Sources/CUAStreamCore` | Pure logic: command parser, key/hotkey tables, settled detector, held-state bookkeeping, attribution and guard decision core, run-dir store, marked-event poster |
| `Sources/CUAStreamDaemon` | `CUAStream.app` (bundle id `io.github.openskydive.cuastream`): capture, recorder, event-tap guard, indicator, doctor controls |
| `Sources/cuastream` | The CLI |
| `Tests/CUAStreamCoreTests` | Unit tests (`make test`) |
| `compat/cua` | Minimal `cua`-compatible shim (cliclick) |
| `scripts/` | Attribution and lineage smoke tests (need a session with Accessibility access) |
| `install.sh` | The one-line installer |

## Not in v1

Virtual-display capture, voice, remote transport, and any policy layer.
