# SPEC — cua-stream (OpenSkydive): streaming computer use on a local loop

Version 1.0 — 2026-12-18 (guard revised 2026-12-18, commit "guard: never drop input").

## 1. What this is

A companion layer for an agent that already drives macOS through real CGEvents. It adds three
things, all running on the same Mac as the agent:

1. **Streaming capture.** ScreenCaptureKit runs continuously instead of one `screencapture` per
   decision. The agent reads the *latest* frame at any moment and can ask "has the UI settled?"
   before acting. Screenshot polling is blind to animated and transient UI (a sliding sign-in
   panel, for example); a settled check closes that gap.
2. **A text command adapter.** A small model-facing vocabulary (`move`, `click`, `drag`, `key`,
   `text`, `scroll`, symbolic hotkeys, hold/release) translated onto a `cua`-compatible CLI and
   cliclick, which inject real CGEvents.
3. **A stop/takeover guard.** Esc×2 halts a run. Any input that the adapter did not post takes
   over and releases held keys and buttons. An on-screen indicator shows while a run is live.

The `cua` CLI is consumed through its command line and is not modified. This repository ships a
minimal cliclick-based stand-in (`compat/cua`) for machines that do not have one.

## 2. Non-goals

- **No policy/safety layer.** No per-action review, no forbidden-target lists, no approval gates
  inside the driver. The person running it sets their own stop and takeover rules (§3.1, §5).
- **No remote transport.** No WebRTC, no signalling server. The loop is local.
- **No metering**, no plan gating, no usage windows.
- **No voice loop** in v1.
- **No persistence of screen content** beyond the run directory's frame ring and an opt-in
  H.264 recording. The frame ring is deleted on `stop` unless `--keep` is passed.

## 3. Components

One Swift package, two products.

### 3.1 `CUAStream.app` — the daemon (bundle id `io.github.openskydive.cuastream`)

An LSUIElement agent app that holds the TCC grants (Screen Recording, Accessibility). It runs one
*run* at a time. Subsystems:

- **Capture engine.** `SCStream` on a selected display or window (`SCContentFilter`), default
  12 fps (configurable 1–30). Frames go from `CMSampleBuffer` to JPEG (quality 0.7, native
  resolution) in the run directory: `frames/frame-<seq>.jpg`, `latest.jpg` for the newest frame,
  and `frames.jsonl` with `{seq, ts, diff, settled}` per frame. `diff` is the mean absolute luma
  difference against the previous frame on a 64×36 downscale. **Settled** means `diff` is below
  the threshold (default 0.002) for a continuous quiet window (default 400 ms). The ring keeps
  the last 300 frames.
- **Recorder (optional).** With `--record`, the same sample buffers feed a
  `VTCompressionSession` H.264 encoder and an `AVAssetWriter` MP4.
- **Guard (event tap).** A session-level `CGEventTap` that owns run state. In a run it is
  **listen-only**: the WindowServer never waits on it and it cannot delay or drop input. It is
  serviced on its own thread; the control-state flip happens on that thread at once, and the
  STOP/TAKEOVER side effects run on the main thread *after* the event has been returned.
  - **Esc×2**: two Esc keydowns ≤700 ms apart → **STOP**.
  - **Takeover**: any keyboard or mouse event that is *not attributable to the adapter* (§5) →
    **TAKEOVER**.
  - On STOP or TAKEOVER: the state flips in `control.json`; every key and button the adapter is
    holding is force-released by the daemon; the indicator hides; the run ends. Later
    `cuastream do` calls refuse with exit 8.
  - Only `doctor`'s own Esc×2 self-test uses a filtering tap, and it swallows only its own
    synthetic Esc pair.
- **Indicator.** A borderless, non-activating `NSPanel` at the top right of the captured
  display for the run's lifetime: `● CUASTREAM LIVE — Esc×2 to stop`. It never takes focus. When
  a full display is captured it is visible in frames by design, so the agent sees that a run is
  live.

### 3.2 `cuastream` — the CLI (the agent's interface)

```
cuastream start [--display N | --window ID] [--fps N] [--record FILE]
                [--run-dir DIR] [--json]
    Launch a CUAStream.app run; wait for the first frame and a live guard;
    print {run_id, run_dir, display, pid}. Exit 6 if a TCC grant is missing.

cuastream frame [--out PATH] [--wait-settled MS] [--json]
    Copy the newest frame to PATH (default: print its path).
    --wait-settled blocks until settled (or MS elapses → exit 1 with meta).

cuastream do <command> [args...]        # one command per call
    Refuses (exit 8, posts nothing) unless the run is live.

cuastream status [--json]
cuastream stop [--keep]
cuastream doctor [--json]   # signing identity, cua + cliclick presence, TCC preflight,
                            # and positive controls run inside the app's own identity
cuastream commands          # print the §4 vocabulary
```

Run directory: `~/Library/Application Support/cuastream/run-<id>/`. One live run at a time;
`start` refuses while another run is live.

## 4. Command vocabulary → cua mapping

Coordinates are screen **points**. One command per `cuastream do` call.

| Command | Meaning | Implementation |
|---|---|---|
| `move X,Y [SPEED]` | move cursor | `cua move X Y`; SPEED ∈ fastest (immediate) / balanced (4-step glide) / deliberate (10-step glide) |
| `click [X,Y] [left\|right\|middle]` | click (at point, or current cursor) | `cua click X Y` / `cua rclick X Y`; middle is posted by the adapter |
| `dblclick X,Y` | double click | `cua dblclick X Y` |
| `drag X1,Y1 X2,Y2` | press-drag-release | `cua drag X1 Y1 X2 Y2` |
| `scroll DY[,DX] [X,Y]` | scroll wheel | `cua scroll up/down/left/right <amt> [x y]` |
| `key NAME` | one key (return, esc, tab, arrows, f-keys…) | `cua key NAME` |
| `key_hold NAME` | hold a key/modifier/button down | posted by the adapter with the attribution marker; recorded in `held.json` |
| `key_release NAME` | release a held key | posted by the adapter; removed from `held.json` |
| `release_all` | release every held key/button | posted by the adapter for all of `held.json` |
| `text <string>` | type a string | `cua type -- <string>` |
| `hotkey <symbolic>` | macOS symbolic hotkey | table below, via `cua hotkey` / `cua key` |
| `sleep MS` | wait | local sleep (state re-checked after) |
| `wait_settled [MS]` | wait for UI settle | frame pipeline (§3.1); exit 1 on timeout |
| `inspect` | observation bundle | latest frame path + `cua tree` snapshot path for the frontmost app |
| `hangup` | end the run | = `cuastream stop` |

Symbolic hotkeys: `spotlight` (⌘Space), `mission_control` (⌃↑), `space_left` (⌃←),
`space_right` (⌃→), `app_windows` (⌃↓), `screenshot_full` (⌘⇧3), `screenshot_region` (⌘⇧4),
`screenshot_window` (⌘⇧4 then Space), `launchpad` (F4), `show_desktop` (F11). The table is data,
extensible without a rebuild.

## 5. Takeover attribution

The guard must tell *adapter-posted* input from *human* input. cua/cliclick events are posted
from other processes and carry no marker the adapter controls. Three mechanisms:

1. **Event marker.** Events the adapter posts itself (hold/release, middle click, force
   releases) carry `eventSourceUserData = 0x43554153`.
2. **Intent window.** Before each `cua` invocation the adapter appends an `open` intent record to
   the run directory and a `close` record after it exits. The guard attributes any event inside
   an open window (±75 ms slack) to the adapter. Any unmarked event outside every window is
   foreign and takes over.
3. **Lineage veto (best effort).** When the poster's parent chain can be read and does not
   include the `do` process, the event is foreign even inside a window.

A foreign event that lands inside a ~100 ms posting window can be attributed to the adapter; the
*next* foreign event outside a window takes over. That is the stated limit of this design.

cua's own typing guard (exit 7 on recent human input), where present, stays in force as a second,
independent layer.

**Secure input:** while macOS secure input is active (a password field has focus), the event tap
may not see key events. The guard then reports `guard_degraded: secure_input` in `status.json`,
and Esc×2 may not register until secure input ends. This limit comes from the OS.

## 6. TCC and signing

- TCC keys Screen Recording and Accessibility grants on the code-signing designated requirement.
  A certificate signature with an explicit `--identifier` gives `identifier + team`, which is
  stable across rebuilds. An ad-hoc signature is keyed on the cdhash, so its grants must be given
  again after every rebuild.
- Verification is a **positive control**, never the Settings checkbox: `cuastream doctor` passes
  only if a live 1-second capture returns non-blank frames, the tap self-test (a daemon-posted
  synthetic Esc pair) fires STOP, and a probe mouse event that fires TAKEOVER is also seen
  downstream by a second listen-only tap.
- If a grant is missing, `doctor` prints the System Settings pane and the app path.

## 7. Risks and open questions

- ScreenCaptureKit on a *virtual display* is unproven; v1 targets a real display or a named
  window on it.
- Electron windows expose degraded Accessibility trees; capture is pixels and is unaffected, but
  `inspect`'s AX half degrades with the `cua` CLI.
- Another app's filtering HID-level event tap can stall or drop input for every process,
  upstream of this guard. See README "Known environmental issue".
