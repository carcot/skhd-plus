# Emacs modifiers in Rex

Revised design, 2026-12-20. Baseline checkout `e5697a1`. Design and recorded feasibility evidence only. Carl has explicitly paused implementation. Historical design snapshot: [the keyboard handoff](KEYBOARD_HANDOFF.md) records subsequent implementation and physical verification of skhd owner tracking and modifier delivery.

## Critical path and decisions

Stage A is incomplete. Before designing or implementing an adapter, resolve these physical go/no-go questions in the disposable raw reader:

1. Does Rex report standalone sided Control and Command press/release, including overlapping sides, and do required Option keys retain the necessary base/layout identity? If not, the five-modifier mapping cannot be reconstructed from the ordinary Kitty stream.
2. Do required physical Left Command chords actually reach the terminal? If Rex, AppKit or existing skhd bindings consume them, the Meta path needs native support or a separately proved alternative. Right Command retains UI behavior.
3. Is there a distinguishable Fn/Hyper event or marker and a safe destination-bound path? This is an independent follow-on decision in [REX_HYPER_DESIGN.md](REX_HYPER_DESIGN.md). A failure here does not block the five-modifier profile.

**Approval needed before ordinary use:** Carl has specified Left Command alone as Meta. If an unbound Right Command chord reaches the armed Emacs terminal, the proposed policy is to suppress that entire chord (including associated text and repeat/release) rather than misinterpret it. Keep UI-bound Right Command behavior. Do not enable this suppression without Carl's agreement or proof that the UI already consumes the relevant chords.

## Goal

First deliver five independent Emacs modifiers through the existing keyboard profile in Rex, if Stage A confirms the physical input path. Hyper is a separate follow-on. Keep the existing tap/hold rules and normal keyboard behavior outside the enabled terminal. Avoid per-key Emacs and Karabiner translation tables.

| Physical or resolved key | Emacs modifier | Kitty bit |
|---|---|---:|
| Shift (either side) | `S-` | 1 |
| Option | `A-` | 2 |
| Right Control, including Caps Lock hold | `C-` | 4 |
| Left Control, including Tab hold | `s-` | 8 |
| Left Command | `M-` | 32 |

The live Rex-specific configuration was rechecked: Caps Lock tap emits Escape and hold Right Control; Tab tap emits Tab and hold Left Control. The general Caps Lock rule emits F20, consistent with the older setup document. While held, Caps Lock and Tab must produce the same logical modifier as their corresponding Control keys. Holding both Control keys yields Control+Super. Option+Left Command yields Alt+Meta. Right Command retains its existing behavior. The five-modifier profile has 32 logical masks; physical chord availability depends on OS and Rex shortcut ownership. Initial scope is the built-in Mac keyboard and an explicitly armed local Rex terminal running Emacs with `kkp.el`. Other devices, remote terminals, and additional consumers require verification before enablement.

## Existing components and evidence

- The existing development remap agent and root grabber handle app-scoped tap/hold rules on a separate socket; the ordinary high-level skhd service remains independent. See [APP_SCOPED_REMAPS.md](APP_SCOPED_REMAPS.md). On December 19 the grabber acknowledged 26 rules, including the two Rex-specific tap/hold rules.
- `src/grabber/KbState.zig` aggregates modifier bits as Booleans. App-scoped rules require exactly one matched keyboard (`AppScopedRequiresSingleKeyboard`); TapHold has a single engine slot per rule. Multi-device aggregation is an isolated unit-test invariant. `src/CarbonEvent.zig` supplies app identity, not pane identity.
- `src/grabber/main.zig` (`seizeInputCallback`, `emitToVhidd`) receives physical HID events, including vendor-page Fn handling for the function row. `TapHold.zig` resolves tap/hold rules and `AppRuleSelector.zig` latches a device/source selection through release. Existing IPC is in `src/grabber_protocol.zig`, `agent_grabber_client.zig` and `agent_layer_listener.zig`.
- Rex's documented shortcut grammar exposes four modifiers. Super and Meta are aliases for Command. There is no documented independent Hyper/Meta or sided modifier mapping. Rex supports the Kitty keyboard protocol and exposes a terminal `write` method for raw input. Lua bindings execute with a block context. `rex send` without `--submit` also accepts exact input.
- Rex supports Kitty negotiation and a raw-byte terminal API; actual sided physical delivery and native destination-bound input remain unverified.

## Command and shortcut policy

Only Left Command maps to Meta in the target profile. Preserve Right Command's tap/hold and UI shortcuts. On December 20, Rex's connected Mac client keymap reported configuration generation 3 after successful syntax validation and reload. The old Shift+Enter override is gone. Physical Shift+Enter remains to be tested.

The live client keymap reports five explicit overrides:

| Binding | Rex action | Potential terminal conflict |
|---|---|---|
| Ctrl+V | paste | C-v and s-v |
| Cmd+Left / Cmd+Right | move tab backward/forward | Left Command Meta-left/right |
| Alt+Cmd+Left / Alt+Cmd+Right | previous/next tab | Alt-Meta-left/right |

The desk check identifies explicit collisions. The unsided Rex Control binding can consume either physical Control side, including resolved Caps/Tab holds. The reported entries do not establish that all AppKit menus or native shortcuts are absent. Probe physical delivery and ordinary skhd interception during A. Keep remaining bindings pending Carl's direction.

Track both LEFT_SUPER and RIGHT_SUPER for physical wire reconciliation. For a terminal-bound Right Command chord, neither pass through Super (which collides with Left Control) nor remove the modifier and inject bare text. See the approval gate at the top. Both Commands held are likewise outside the supported profile until explicitly defined. An upstream Left Command nonmodifier marker would need the same isolation, autorepeat, ordering, source ownership and loss/release gates as the Hyper follow-on. If the required Left Command events cannot reach Rex, halt the five-modifier path before an adapter spike.

## Architecture choice after Stage A

Native Rex support for sided mapping and correct Kitty encoding is the preferred endpoint. Verify native capabilities first. If absent, five modifiers can potentially use existing Rex Caps/Tab rules without a new grabber transport. The independent ownership bug must still be corrected before ordinary deployment.

**Zero-new-code baseline before the adapter spike.** In a disposable Emacs, stock kkp with `kkp-super-modifier` set to `meta` and `kkp-alt-modifier` to `alt` takes four native wire modifiers directly. It maps both Command sides to Meta and both Controls to Control. This is a limited baseline to verify Command delivery and distinguish binding conflicts. Do not apply it to ordinary use or carry `kkp-super-modifier = meta` into the five-modifier adapter: logical Super must remain Emacs Super and only Left Command generates Meta.

**Alt prerequisite.** Before baseline or adapter acceptance, address `iso-transl` in a dedicated disposable Emacs process. `key-translation-map` is global, not terminal-local; do not modify it in a shared multi-TTY Emacs daemon. It installs Alt-prefixed entries in `key-translation-map` alongside its `C-x 8` character table. Identify and disable only conflicting built-in Alt entries for the eligible profile, preserving independent user mappings, C-x 8 and unrelated sessions. Some Alt entries are themselves accent/dead-key prefixes; removing them changes that path. Stage A must distinguish genuine layout/composed text from logical Alt chords and determine which Option dead-key behavior survives. Preserve independent dead-key input where verified; do not promise the same chord both meanings. Use process-specific settings rather than shared-daemon mutation, and verify decoded `read-key-sequence` results across Alt chords. Avoid a hand-maintained per-key user table.

**First adapter after native Rex: dedicated nested PTY.** If native Rex support is unavailable, terminate expanded outer Kitty input at the PTY boundary and give a dedicated Emacs process the normal inner mode (stock kkp flags 5). This supersedes the Emacs receiver-first spike. Gemini's local Emacs 30.2 experiment showed that `read-char`, `read-char-exclusive`, `read-event`, `read-quoted-char` and `interactive "c"` can read literal Escape from a report-all-key sequence. The architect verified the low-level reader paths in Emacs `lread.c` and `simple.el`: they bypass `input-decode-map`. A kkp decoding-map advice cannot intercept every consumer. Standalone modifier/release frames would also enter the ordinary input queue. Effects on `input-pending-p`, idle timers and redisplay must be measured against stock behavior. Do not enable expanded report-all/event-type mode directly on a stock Emacs TTY. A deeper native input-reader change is out of scope.

The dedicated proxy owns the ordered stream and virtualizes outer/inner Kitty state. Keep stock inner event semantics and filter standalone modifier and release traffic before it reaches Emacs, preserving text and negotiated escape sequences. Only one adapter owns the stream and terminal mode. Implementations remain paused.

```
Physical keyboard -> existing grabber/tap-hold -> Rex Kitty encoder
                                                       |
                                     one ordered input v
                          dedicated nested PTY adapter
                          (after native Rex evaluation)
                                                       |
                                                       v
                                             Emacs key events
```

A raw Rex write to a disposable reader proves transport only. A separate RPC writer races native input, and a generic synthetic CGEvent-to-Lua carrier is retired. Keep credentials and connections out of the privileged grabber.

## Input protocol and state reconciliation

1. In a disposable Rex raw reader, query effective outer flags and request and verify all five outer enhancement bits (31): disambiguation (1), event-types (2), alternate codes (4), all keys (8), and associated text (16). Associated text is required for the PTY path because flag 8 suppresses ordinary UTF-8 text. Verify standalone left/right Control press/release including both held, sided Command/Option availability and Right Command preservation, repeats, focus-in/out, and Caps/Tab output. A documented Kitty implementation does not prove all these extensions work. Stop if essential sided or lifecycle information is missing.
2. Translate the ordered input stream from standalone modifier transitions. Keep base/shifted/layout key codes and associated text as requested. Verify associated text for lowercase, Shift punctuation, Caps Lock, Option+x, dead-key prefixes/commits, non-US layouts, IME/multi-codepoint commits and repeats. Preedit/dead-key events may legitimately carry no committed text. Pure text events (key code 0) cannot prove modifier neutrality. Functional keys, standalone modifiers and releases need not have associated text. Test Enter/Tab/Backspace (13/9/127) and modified variants against stock inner input, including observed legacy Backspace 0x7f versus 0x08. If Rex or macOS already discarded base-key identity, do not guess from the composed glyph. Native support remains preferable for layout/text fidelity.
3. In the nested PTY adapter, restrict use to a known dedicated Emacs process and eligible terminal consumer. Invalidate state on mode/terminal changes, suspend/resume, focus loss, disconnect and teardown. Require a separate path to close the dedicated pane if mode restoration is uncertain. Test ordinary text, focus, paste, low-level readers and no duplicate decoder ownership. Shared-daemon use is out of scope.

### Wire-state reconciliation

After each standalone transition, compare tracked sides to the aggregate fields on trustworthy complete ordered outer keyboard frames in the current focused mode epoch. Kitty specifies post-transition modifier bits, including a same-family release while another side remains held. Stage A must record Rex standalone press/release self-bit conventions (including both Controls and both Commands). Normalize to post-transition only if measured and unambiguous; a nonconforming standalone convention never exempts ordinary frames from reconciliation. Repeats add no owner. Normalize protocol fields and handle lock bits separately. Missing Alt/Shift bits on plain text do not establish release; the following recovery applies specifically to Ctrl and Super.

- Set aggregate with no known side is ambiguous. Discard the affected chord, invalidate the epoch and disarm.
- Clear aggregate with a stale tracked side positively establishes that family is inactive for this frame. Clear its shadow owners. If a fresh base-key press has **both Ctrl and Super clear**, verified Shift/Alt state, no other ambiguity, and no known focus/mode/input gap, deliver it once. Otherwise discard the chord. In either case invalidate stale sided tracking and require verified neutral rearm before further sided translation. A missed side swap in the other family can preserve its aggregate bit while changing logical meaning.
- A known `discard-input`, focus or mode change invalidates the epoch before processing subsequent frames. Quarantine orphan repeats/releases. Count stale-side mismatches, discarded chords and rearm frequency during C-g, refocus and ordinary input. Measure before relaxing recovery. Do not reconstruct a key from an unknown side or replay a delivered press.

A nonmodifier marker lacks an aggregate bit; Hyper lifecycle and rearm require separate evidence in the follow-on design.

### Normal input transform (five-modifier profile)

Upstream kkp 0.4 advertises only Kitty enhancement bits 1 and 4. Its decoder splits the modifier field on `:` and reads the first subfield; event type is discarded. An unfiltered key release can consequently execute the command again.

The adapter requires verified outer mode 31 including associated text (16), report-all-keys (8) and event-types (2); the stock inner decoder expects press-oriented mode 5. Track sided modifier transitions and compare their union with the outer wire mask before any remap. Consume modifier events and all key releases internally; emit one logical press for each physical key-down and one for each real repeat. Never synthesize a press for a release.

Map Left Control to Super, Right Control to Control, Left Command to Meta, Option to Alt, and preserve Shift. Apply the approved Right Command policy. Keep logical key and text metadata consistent with the inner mode; preserve ordinary UTF-8 text, legacy Enter/Tab/Backspace exceptions and requested alternate key codes. The PTY adapter emits inner-mode bytes. When inner mode expects committed text, emit the complete associated-codepoint sequence as UTF-8 once per press/repeat or pure text commit. Do not invent text from keycodes or infer consumed modifiers from composed glyphs. Emit functional keys as negotiated, including observed legacy Enter/Tab/Backspace behavior. Do not emit expanded unmodified ASCII frames, standalone modifier frames or release events to the child.

Worked trace, with Kitty `CSI` notation and no lock bits:

| Outer event | Adapter action / inner output |
|---|---|
| Tab held → Left Control press `CSI 57442;5u` | Track left side, consume |
| x press `CSI 120;5u` | `CSI 120;9u` → `s-x` |
| x repeat `CSI 120;5:2u` | `CSI 120;9u` → one additional `s-x` |
| x release `CSI 120;5:3u` | Consume, no command |
| Left Control release `CSI 57442;1:3u` | Clear left side, consume |

Caps Lock hold gives Right Control press code 57448; the corresponding x press yields `CSI 120;5u`, or `C-x`. Without a repeat there is exactly one command in either trace. Verify the real Rex trace first, including release masks and separately delivered associated text. `LEFT_SUPER`/`RIGHT_SUPER` codes are 57444/57450, respectively, in Kitty; track both for outer aggregate reconciliation.

### Kitty encoding examples

Simple `x` press events use `1 + logical bitmask` with no lock bits. The table is a wire-format example under appropriate negotiated flags; the input adapter must respect special key, alternate code, text, lock and event fields.

| Logical input | Kitty bytes (ESC written as `\x1b`) |
|---|---|
| Shift+x | `\x1b[120;2u` |
| Alt+x | `\x1b[120;3u` |
| Control+x | `\x1b[120;5u` |
| Super+x | `\x1b[120;9u` |
| Meta+x | `\x1b[120;33u` |
| Control+Super+x | `\x1b[120;13u` |
| Alt+Meta+x | `\x1b[120;35u` |

Check installed kkp, effective flags and setup/teardown hooks. The initial adapter leaves optional legacy wrappers disabled. Its CSI-u C-g cannot interrupt a synchronous subprocess before Emacs reads input. Upstream `kkp-with-legacy-keys` can restore raw C-g around a call without legacy re-encoding: it sets flags to 0 and restores saved enhancements with `unwind-protect`, without necessarily running setup/teardown hooks.

A future coordinated adapter may honor the child’s temporary legacy request, disarm and reset before switching modes, restore correct raw input semantics during the window, and verify outer flags and current consumer before reacquiring expanded mode and neutral rearm. Preserve base kkp activation and avoid nested restoration conflicts. A stock restore of flags 5 may remove the additional 2/8 tracking bits. Verify this before enabling the optional setting.

Verify raw Shift separately because Emacs may canonicalize Shift+x as X. Include function keys and combinations.

## Independent grabber ownership correction

### Source-aware modifier ownership

Verified existing bug: `HidSeize.zig` supplies `device_id` and raw usage, but `main.zig:seizeInputCallback` remaps usage before constructing `TapHold.Event`, which contains only page/usage/pressed. `emitToVhidd` merges all origins in `KbState.applyModifier`, assigning a Boolean. Tab held as Left Control plus physical Left Control drops the bit when either releases; Caps Lock/Right Control has the same defect. No downstream decoder can recover the lost source.

Fix separately before ordinary five-modifier integration: bounded distinct-owner sets for resolved usages, keyed by device generation/identity, physical page/raw usage and synthetic role/slot. Carry provenance through original events, TapHold buffering/timer, synthetic hold and tap-modifier outputs. Effective virtual report stays pressed until the final owner releases. Anonymous refcount increments are insufficient for repeated/duplicate downs, duplicate/unmatched/stale ups and replay after teardown. Track ownership before remapping, release/reset on device loss and teardown, and cover converging nonmodifier remaps too. Unit-test both press/release orders for Tab+lctrl and Caps+rctrl, duplicate/repeat downs, late releases, simulated simultaneous devices, timer replay, tap modifiers, reset while held, and device-generation reuse. Live app-scoped tests retain the existing single-matched-keyboard gate; test safe refusal on attach/hotplug and scope of unseized external input. Do not introduce per-device TapHold engines in this fix. Preserve existing latched app rules and neutral reports on release.

## Routing and failure invariants

- Default off. Explicitly arm one verified consumer/pane. Device attribution must be preserved upstream; VirtualHIDDevice merges sources and CGEvent keyboard layout class is insufficient. If unselected keyboards can reach the adapter, prove supported behavior or deactivate on uncertainty. No claims of physical-device filtering downstream.
- Existing ordinary skhd hotkeys or macOS/Rex shortcuts may consume desired Emacs chords. Probe the actual physical input path and resolve conflicts in Stage A; the nested PTY adapter adds no second event tap.
- At most one path per event and ownership latched through release. Preserve independent sources when modifiers overlap. On focus loss, suspend/exit, mode change, reload, sleep/wake, secure input, disconnect, stale/unknown delivery or overflow, invalidate activation and require neutral state and explicit rearm. Apply the narrow current-frame exception in Wire-state reconciliation only before invalidation; release upstream virtual owners when the relevant upstream profile is active. Never replay a possibly delivered event or retarget it. Failed chord loss is preferable to duplicate or wrong-target input; unrelated normal typing and releases must remain correct.
- Bounded nonblocking PTY stream processing and queue. Preserve ordinary hotkeys, existing tap/hold ownership, normal text and independent rollback outside profile. Counters and timing only; avoid logging input or credentials. Measure baseline vs prototype p50/p95/p99 event-to-child latency and repeat accuracy. Experimental added latency targets: p95 below 5 ms, p99 below 15 ms, revise with measured evidence. No keyboard lockout when the experiment fails.

## Rearm and failure behavior

Define three distinct transport/translation states:

- **OFF/restored:** outer prior mode restored, no translation or expanded-frame filtering. No press+release rearm proof is available in legacy/flag-5 input. To reenable, establish the dedicated consumer, acquire/verify expanded outer mode, drain across a synchronization barrier and enter FILTERING before a fresh rearm gesture.
- **FILTERING/disarmed:** the live PTY owns a confirmed expanded outer mode and filters/drains modifier and release frames. Quarantine terminal keyboard input other than the deliberate rearm gesture; silent stock fallback could change Tab+x to C-x or Left Command+x to s-x. Provide a persistent visible paused/armed indicator and trusted independent rearm or exit affordance. Preserve app-level navigation/rollback. An explicit user choice may restore stock input by entering OFF; never buffer rejected keys for replay. If no visible safe rearm path exists, end the disposable session and restore modes. Unknown consumer, transport failure, unrecoverable mode uncertainty or legacy-window transition requires restore/teardown or close.
- **ARMED:** apply the approved sided five-modifier transform with the normal invariants. A state mismatch or focus loss invalidates tracking and returns to FILTERING only while the eligible consumer and both modes remain verified; otherwise restore/teardown.

Rearm is a deliberate unmodified gesture available while FILTERING, e.g. a reserved function key. Select the focused eligible terminal, confirm outer and inner modes, release modifiers and consume a fresh unmodified probe press plus matching release in the current epoch. Require clear relevant wire aggregate bits, no unresolved presses and no orphan repeat/up. Arm only subsequent events. Clear bits establish effective wire neutrality for those families; pending tap-holds, Fn, base keys and external devices can be invisible. Strict physical neutrality requires independently verified evidence.

Measure actual lost-release and focus transition rates in Stage A. Trial manual rearm first; evaluate automatic rearm after focus loss or legacy transition only if verified fresh neutral frames, intact event ownership and consumer/mode synchronization prove it safe. A stale frame, empty shadow set or focus event alone is insufficient. Never replay or retarget ambiguous input.

## Future work and acceptance gates

| Work | Evidence required |
|---|---|
| A. Physical wire probe | Finish the three go/no-go questions at the top and the limited stock-kkp baseline (subject to physical input and Alt prerequisites). Verify sided events, both-side overlap, Command interception, Option layout/text, existing shortcuts, focus loss/reacquisition, repeats/releases, visible mode transitions, and outer flag-31 associated-text fidelity (including multi-codepoint commits and functional-key exceptions). The raw-byte and decoding proof below is already complete. No remap or configuration change. |
| B. Five-modifier adapter spike | Only if A confirms required input and explicit implementation authorization is received. Prefer native Rex support; otherwise test a dedicated nested PTY adapter. Prove inner flag-5 behavior in Emacs low-level readers, including C-q and interactive character prompts, and compare input-pending/redisplay/idle behavior with stock input. Prove the normal-path transform, sole mode ownership, repeat/release filtering, setup/recovery, neutral rearm, and explicitly approved optional legacy-mode behavior if included and all 32 logical masks. PTY integration is conditional on native support being unavailable. |
| C. Independent HID ownership bug | A confirmed live defect, independently testable and not blocked on A/B. Can be undertaken as a separate first implementation task once Carl authorizes programming. Test source ownership, stale/duplicate releases, single-device live scoping and existing remap behavior. No bug fix is attempted during design review. |
| D. Five-modifier integration and trial | Require successful A/B, C, and confirmed Right Command policy. Test native text/shortcuts, focus/lifecycle, modifier overlap and ordered input; measure added latency. Guarded signed trial with existing keyboard ownership, independent timed rollback and separate physical acceptance before ordinary use. |
| Follow-on: Hyper | Separate [Hyper design](REX_HYPER_DESIGN.md); independent native Fn/marker go/no-go. Failure does not block five modifiers. |

For any future skhd changes, use localized unit tests, `src/tests.zig`, `zig build test`, `zig build` and guarded signed deployment in [FORK_RELEASE.md](FORK_RELEASE.md). Documentation-only work needs no source build or cleanup.

## Preliminary Stage A evidence (2026-12-19)

- Installed local Rex CLI/server version 1.0.1, API revision 31. Actual server methods include `client.key`, `client.keymap`, `session.focus_block` and terminal `modes`. The documented snapshot of a session's focused block is not proof of actual client keyboard focus or palette/search state. No destination-bound marker hook has been demonstrated.
- Disposable raw terminal query returned flags 0; push of 31 returned 31. On DECSET 47, 1047 and 1049, alternate-screen queries returned 0. An alternate push returned 31 and pop followed by DECRST restored main 31 in every case. This directly verifies independent active-screen stacks on the installed server. RIS/DECSTR and races remain untested.
- `rex send` with exact six CSI-u test sequences delivered all six byte sequences unchanged to the isolated raw reader. This is an API transport proof, not physical key delivery or native encoding proof.
- Local Emacs 30.2 has no `kkp` on the default clean load path or in the inspected local ELPA directory. Downloaded upstream kkp 0.4 solely to a private temporary test directory, loaded it successfully, and ran disposable Emacs with `-Q` and `kkp-alt-modifier` set to `alt`. Raw input produced `S-x`, `C-x`, `s-x`, `H-x` and `M-x`; `A-x` became `×` because Emacs's built-in `iso-transl` had installed `[215]` in `key-translation-map`. Clearing only that conflicting binding in the disposable process yielded all six expected `read-key-sequence-vector` results. The direct kkp decoder also returned six distinct values. No user Emacs configuration or installed packages were changed. This establishes the Alt prerequisite above; no user settings were changed.
- **Pending:** actual physical side-specific Control/Command, left Command UI interception, Fn/F24 and focus lifecycle. Rex.app Remote Control is disabled; selecting the disposable raw reader by CLI was refused. User was asked to select `skhd Stage A probe` manually and press the specified physical chords. No physical key events received at the time of this record. The raw probe times out and restores its main flags/termios; it can be relaunched if needed. Stage A is partial, with Stage B and live Fn changes blocked on physical evidence.

## Remaining decisions

Stage A physical delivery is the immediate unresolved question. The installed Rex keymap desk check is complete for explicit reported bindings; stock kkp baseline and scoped Alt cleanup remain planned tests. Confirm the Right Command non-UI suppression policy with Carl before ordinary use. Evaluate native support, then the nested PTY adapter only after the probe. Hyper and source-aware ownership remain independently tracked; review history is recorded in `SESSION_LOG.md`.

## Adapter appendix: nested PTY protocol details

Use only if native support cannot meet the acceptance gates and Stage A passes. No PTY implementation or input interception is authorized during this review.

The nested PTY proxy must own a known outer keyboard mode and virtualize the child's inner query/set/add/remove/push/pop flags with main/alternate-screen stacks. Forwarding inner pushes unchanged may erase outer flags required to track physical modifiers. Consume only the proxy's own replies, answer inner queries from inner state, and preserve other responses, split CSI, UTF-8, OSC/DCS, bracketed paste, mouse, focus and unknown sequences. Restore outer flags and termios on teardown, including supervised crash recovery before reusing a parent shell; close the disposable pane if restoration is uncertain.

### Screen/reset synchronization barrier

Kitty specifies independent main and alternate stacks. Emacs `smcup` can switch away from the startup flags into an empty stack. Parse complete child-output control sequences, including combined DECSET/DECRST parameters 47, 1047 and 1049, RIS and DECSTR; exclude matches embedded in OSC/DCS or partial sequences.

Before forwarding a screen change or reset, disarm and invalidate tracked keys and stop translating pending input. Maintain separate virtual child stacks and switch/reset according to the verified Rex behavior; the protocol does not guarantee every reset clears the Kitty stack. On the new active screen, establish the required outer flags using an idempotent set and query (`CSI ? u`), and reestablish focus reporting as necessary. Track the prior outer flags for each touched screen and restore them on exit; avoid accumulating pushes on repeated switches. Allow one outstanding untagged query; serialize later screen/reset output until confirmed with bounded buffering. A flags reply establishes only effective flags, not actual focus, screen identity or neutral key state.

If screen identity or a reply is uncertain, time out, disarm and restore or close the disposable test. Do not reinterpret ambiguous events queued across the barrier. Re-arm only with confirmed flags and verified neutral keys. Test Emacs startup, repeated and rapid opposite screen transitions, both stacks, combined/partial control sequences, RIS/DECSTR, pending input, stale replies and recovery.

### Consumer and lifecycle

Arm only a known direct Emacs child in an explicitly dedicated pane. Track child process/foreground process group, Kitty negotiation and consumer lease; suspend/exit, mode change, subprocess/password interaction, focus-out, device/connection failure, and unknown consumer disarm translation. Hooks alone fail on SIGSTOP/SIGKILL. Even an unchanged PTY or active Kitty flag stack cannot prove who consumes input. Exclude shell/password interactions from the initial profile. DECSET 1004 focus reporting may reset state on CSI O only when proven reliable; missing modifier releases require verified neutral state before explicit rearm.

## References

https://sw.kovidgoyal.net/kitty/keyboard-protocol/

https://www.superlogical.com/rex/docs/reference/lua

https://www.superlogical.com/rex/docs/reference/api

https://www.superlogical.com/rex/docs/customize/keyboard-shortcuts

https://www.superlogical.com/rex/docs/reference/cli

https://github.com/benotn/kkp

Emacs 30 input-reader and keymap definitions used in the architecture review:

https://raw.githubusercontent.com/emacs-mirror/emacs/emacs-30/src/lread.c

https://raw.githubusercontent.com/emacs-mirror/emacs/emacs-30/lisp/simple.el

https://raw.githubusercontent.com/emacs-mirror/emacs/emacs-30/src/keyboard.c
