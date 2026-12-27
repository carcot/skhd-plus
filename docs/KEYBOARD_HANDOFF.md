# Keyboard remapping handoff — 2026-12-27

## Scope and current status

Carl wants skhd+ to handle keyboard input correctly. The longer-term goal is all six Emacs modifiers in Rex with a simple configuration. After extensive design review and physical testing, Carl narrowed programming to skhd correctness, leaving terminal encoding and Emacs integration to their respective components.

The skhd ownership correction is implemented, installed and physically tested. The opposite-side Control release anomaly below was reproduced while Tab-hold supplied Left Control; that Tab remap has since been removed. Live observations from that test confirmed correct virtual HID and macOS sided transitions in the Caps-first sequence. Ordinary typing and the tested taps and same-output modifier holds worked at that time. Preserve the working installation. If two-sided Control chords are restored later, investigate Rex's standalone modifier direction before relying on them. There is no evidence establishing a physical keyboard defect.

## Workspace and configuration

/Users/carlcotner/dev/skhd.zig

https://github.com/carcot/skhd-plus

The installed grabber includes the ownership correction committed in 63b25a8. The removal of Tab remaps was applied through a configuration reload, without replacing the grabber bundle.

The live configuration has 17 rules, including one built-in-keyboard Rex-specific Caps Lock rule, app identifier com.superlogical.rex. Carl clarified that there is one physical Control key. Caps Lock generates the other Control side. Tab has no remap rule.

| Physical key | Rex tap | Hold / desired Emacs meaning |
|---|---|---|
| Caps Lock | F20 | Right Control, C- |
| Tab | Native Tab | Native Tab; no modifier remap |
| Physical Control | Native Control | Left Control, s- |
| Left Command | Existing behavior | Meta, M- |
| Right Command | Existing behavior | Preserve UI shortcuts |
| Option | Existing behavior | Alt, A- |
| Shift | Existing behavior | Shift, S- |
| Fn/Globe | Existing behavior | Hyper, H- (future) |

Tap and release Caps Lock, then press a configured letter for YabaiSpaces. YabaiSpaces consumes F20 directly. Tab now passes through as a normal Tab in Rex and other terminals; holding it no longer selects Left Control. Caps Lock hold still selects Right Control in Rex. The native Emacs and Portacle Caps Lock passthrough rules remain unchanged.

To reproduce the remap file, copy the [tracked configuration](KARABINER_MIGRATION.skhdrc) from the device declaration onward. The first four shortcuts belong to the separate high-level service.

Live remap file

/Users/carlcotner/.config/skhd/remap.skhdrc

Rex configuration

/Users/carlcotner/.config/rex/init.lua

Carl also reported Shift+Enter becoming Enter. Removed Rex's explicit shift+enter binding that sent plain Enter. Lua syntax passed and config reload published generation 3. Physical Shift+Enter produced CSI 13;2u and CSI 13;2:3u. Remaining explicit shortcuts include Ctrl+V paste, Cmd+Left/Right tab movement, and Alt+Cmd+Left/Right tab switching. These can consume Control/Super and Meta chords. Further changes need a separate shortcut decision.

## Completed skhd correction

The previous grabber stored one Boolean per virtual modifier. Physical Control and Tab-hold both targeted Left Control, so releasing either while the other was held cleared the shared bit. Synthetic holds, tap modifiers and physical keys had no distinct ownership in the final report. The same issue applies to other sources sharing an output.

Implemented bounded distinct-owner tracking preserving source and role through tap/hold and final state. Overlapping owners acquire the output only once; final release clears it. Physical aliases are coalesced before shared tap/hold rules, buffered events retain ownership, and physical routes are latched through release. Device recognition transitions, matching metadata loss, media/literal F-row routing and teardown are handled. The live app-scoped implementation still supports one matched keyboard; multi-device owner tests do not establish live multi-device support.

Changed files:

/Users/carlcotner/dev/skhd.zig/src/grabber/KeyOwnership.zig

/Users/carlcotner/dev/skhd.zig/src/grabber/KbState.zig

/Users/carlcotner/dev/skhd.zig/src/grabber/TapHold.zig

/Users/carlcotner/dev/skhd.zig/src/grabber/main.zig

Architecture and independent code review informed the correction, including device-recognition transitions. The final review follow-up did not return. Regression tests cover distinct owners, release orders, buffered/synthetic ownership and independent Control bits.

### Build and verification

Zig 0.16.0 was downloaded and checksum-verified because Zig was missing from PATH. Isolated full build and focused tests passed. Full test baseline was 742/747 passed, four skipped, one existing failure (Hotload.test.hotload file watching). Final result was 778/783 passed, four skipped, the same failure. Zig format and Git whitespace checks passed. The suite is not completely green, although no new failure was observed.

Temporary toolchain:

/private/tmp/skhd-zig-toolchain/zig-aarch64-macos-0.16.0/zig

### Installed state

Carl explicitly authorized installation. Only the root grabber bundle was replaced, using ReleaseSafe and the same Apple Development signing identity and designated requirement as before. Strict/deep signature verification and a non-opening match probe for one built-in keyboard passed. A verified independent 15-minute rollback was armed before the swap, then canceled after successful physical testing. The ordinary high-level skhd and remap agent were preserved. The agent reconnected and acknowledged 26 rules. At handoff the grabber was PID 44954 and the remap agent PID 62578. Treat PIDs as historical snapshots.

Installed executable:

/Applications/skhd-grabber-dev.app/Contents/MacOS/skhd-grabber

SHA-256: 38ce1202d8750b71111f45a1b24dcd448ad910a6dd70d658a620836b983c6a65 (rechecked at handoff).

Previous bundle, root-private and requiring administrator access:

/Applications/.skhd-ownership-cutover-20261220/previous.app

Previous executable SHA-256: b515e0a97e81e18b12e94f8e659f8d4bb9d9ed8213c2adfdeb5b00d7aadfa707.

Socket and grabber log:

/private/tmp/skhd-remap.sock

/var/log/skhd-remap-grabber.log

The ordinary daemon uses a manual user LaunchAgent with label com.jackielii.skhd, following an earlier signing/startup failure. Avoid registering the bundled service in parallel or using self-signed replacement builds. Prior recovery and rollback history:

/Users/carlcotner/dev/skhd.zig/SESSION_LOG.md

/Users/carlcotner/dev/skhd.zig/docs/APP_SCOPED_REMAPS.md

### Physical acceptance

Carl confirmed ordinary typing. Before the Rex tap change, the prompted Rex reader verified Caps Lock tap as Escape, Tab tap as Tab, and plain x, each with press and release. Holding physical Control plus Tab, in both tested press/release orders, emitted exactly one Left Control press, Ctrl+x and Ctrl+y while one source remained held, a final Left Control release, and plain z. The installed ownership correction is verified for these formerly colliding sources.

## Historical opposite-side Control anomaly

The following observations used the removed Tab-hold rule. They do not describe a currently configured Tab behavior.

Caps Lock hold (Right Control) plus Tab hold (Left Control) produces distinct initial presses. Releasing the first side while the other remains held generates a second press of the released side in Rex. The final side's release is correct and ordinary typing resumes. This happened before the ownership correction, and again on the installed corrected build.

Minimal post-install reproduction, Kitty flags 31 (CSI means Escape followed by [):

| User action | Actual Rex wire input |
|---|---|
| Hold Caps Lock | CSI 57448;5u |
| Also hold Tab | CSI 57442;5u |
| Tap x | CSI 120;5u, CSI 120;5:3u |
| Release Caps only | CSI 57448;5u (unexpected second press) |
| Tap y | CSI 121;5u, CSI 121;5:3u |
| Release Tab | CSI 57442;1:3u |
| Tap z | CSI 122;;122u, CSI 122;1:3u |

Expected first release is CSI 57448;5:3u, retaining aggregate Control because Tab still holds Left Control. Kitty modifier field 5 means Control (1 plus bit 4), event type 3 is release and absent type defaults to press. Earlier prompted trials reproduced this in both release orders and with reversed initial press order. Aggregate Control remains correct but the standalone transition is wrong. An adapter cannot safely infer sides by treating duplicate presses as releases.

### Source investigation and Karabiner precedent

The raw grabber uses IOHIDValueGetIntegerValue(value) and the value's pressed state. KbState independently maintains the Left and Right Control bits. emitToVhidd passes state to Vhidd.Client.postKeyboardReport, which writes the modifier byte into report byte 1. The Karabiner virtual keyboard report layout matches: Left Control bit 0, Right Control bit 4. The ordinary skhd event tap listens for key-down and certain other events, excluding flagsChanged and key-up, so no aggregate-direction classifier for these standalone transitions is apparent there.

Relevant source:

/Users/carlcotner/dev/skhd.zig/src/grabber/HidSeize.zig

/Users/carlcotner/dev/skhd.zig/src/grabber/KbState.zig

/Users/carlcotner/dev/skhd.zig/src/grabber/Vhidd.zig

/Users/carlcotner/dev/skhd.zig/src/grabber/main.zig

/Users/carlcotner/dev/skhd.zig/src/skhd.zig

Expected outgoing report bytes for Caps down, Tab down, Caps up, Tab up are 0x10 → 0x11 → 0x01 → 0x00. The reverse release order should yield 0x10 for the third state. Unit tests exercise these cases. The Caps-first sequence is now confirmed by the live measurements below. The observed terminal anomaly does not distinguish a grabber defect, the virtual HID driver, macOS event conversion, Rex or another intervening component.

Karabiner-Elements 16.3.0 corrected a closely analogous software defect in get_modifier_event_type. Previously it used aggregate Control/Shift/Command/Option flags to infer direction. The released side was misclassified as pressed when the other side remained held. The fix uses side-specific NX device modifier masks. Carl asked whether the same fix should apply. The principle applies wherever an aggregate-direction classifier is responsible. The skhd grabber already appears to use sided raw HID input, so locate the defective transition before applying the patch.

https://github.com/pqrs-org/Karabiner-Elements/commit/35ac6caace105e016ea6f5ac6a3363ad77a783f4

https://github.com/pqrs-org/Karabiner-Elements/releases/tag/v16.3.0

https://github.com/pqrs-org/Karabiner-DriverKit-VirtualHIDDevice/blob/main/include/pqrs/karabiner/driverkit/virtual_hid_device_driver/hid_report/modifier.hpp

An earlier architect reviewed the wire traces, confirming the adapter acceptance gate fails. The more recent source-localization architect consultation did not return; attribution remains provisional.

## Live localization — 2026-12-20

Carl performed the prompted sequence in Rex 1.0.1 on macOS 26.6.2 (25G83), with Kitty flags 31. A non-seizing IOHIDDevice observer of the virtual keyboard recorded report ID 1, length 67 and the Control bits in byte 1. A listen-only tail annotated-session CGEvent tap recorded the standalone Control keycodes and masked flags (0x42001).

| Action | HID Control bits | macOS keycode / flags | Rex Kitty frame |
|---|---|---|---|
| Hold Caps | 0x10 | 62 / 0x42000 | CSI 57448;5u |
| Hold Tab | 0x11 | 59 / 0x42001 | CSI 57442;5u |
| Release Caps | 0x01 | 62 / 0x40001 | CSI 57448;5u (incorrect press) |
| Release Tab | 0x00 | 59 / 0x0 | CSI 57442;1:3u |

Ctrl+x and Ctrl+y produced matching press/release frames, while z was plain. The virtual device and macOS session correctly cleared right Control while preserving left Control. The incorrect first release occurs downstream of the annotated-session event tap. Expected Rex wire frame: CSI 57448;5:3u. Inspect the terminal's flagsChanged handler for direction classification using aggregate Control; the changed key's side-specific mask determines direction, while aggregate flags determine the Kitty modifier field. Exact downstream source path remains unconfirmed.

Retained evidence and probe source:

/private/tmp/skhd-sided-GW2die/observe.c

/private/tmp/skhd-sided-GW2die/observer-second.log

/private/tmp/skhd-sided-GW2die/second-reproduction.log

The probe restored Kitty flags and terminal attributes on completion. The observer was stopped and the installed grabber hash rechecked. No grabber change is justified by this trace. Report the reproduction to Rex and verify both release orders after a terminal correction.

### Additional physical modifier verification

A second non-seizing virtual HID and annotated-session observer recorded complete standalone transitions for the requested modifiers. In the clean individual-key sequence, every down returned to the neutral state before the next key. Left and right Control were verified in the previous overlap test.

| Key | Virtual HID state on down | macOS keycode / flags on down |
|---|---|---|
| Left Shift | 0x02 | 56 / 0x20102 |
| Left Option | 0x04 | 58 / 0x80120 |
| Left Command | 0x08 | 55 / 0x100108 |
| Right Command | 0x80 | 54 / 0x100110 |
| Fn/Globe | Top Case report 3, usage 0x0003 | 63 / 0x800100 |

All standard modifier reports returned to 0x00 on release; Fn was removed from report 3 on release and its SecondaryFn flag (0x800000) cleared. The subsequent Fn+x trial produced x in the terminal; the observer did not capture base-key events, so the exact x event flags were not measured. Fn is independently delivered to macOS, but USB HID's standard modifier byte has no Hyper bit. Rex needs native Fn-to-Hyper encoding (Kitty Hyper bit 16). The frozen F24-marker proposal remains unimplemented because it needs destination-bound consumption and repeat/ordering guarantees.

Retained evidence:

/private/tmp/skhd-modifiers-T4CSej/observer.log

/private/tmp/skhd-modifiers-T4CSej/observe.c

For human tests, show exact instructions in the collecting pane. Rex's Cmd+K session-picker Return can send an orphan release to the selected pane. Completion must require the expected test events and matching Return press/release. A probe that advances on any Return release can skip the first test. Use one visible session with manual selection when Remote Control is disabled. Probes query/push Kitty flags and restore terminal attributes and flags on cleanup.

## Deferred Rex/Emacs work and evidence

Gemini, GLM and independent architect reviews informed the design. The initial CGEvent-to-Lua synthetic carrier was retired due to destination selection, Kitty-stack state, focus races, ordering and text fidelity. The five-modifier design and independent Hyper design are frozen. Some present-tense statements in them predate the installed correction and physical results; this handoff supplies the updated status.

/Users/carlcotner/dev/skhd.zig/docs/REX_EMACS_MODIFIERS_DESIGN.md

/Users/carlcotner/dev/skhd.zig/docs/REX_HYPER_DESIGN.md

Stage A findings in Rex 1.0.1 and disposable Emacs 30.2 with upstream kkp 0.4:

- Rex accepted Kitty flags 31. Main and alternate screens have independent stacks. DECSET 47/1047/1049 initialized alternate flags to 0 and main flags 31 resumed upon exit. Six injected CSI-u modifier sequences arrived intact. This establishes byte transport; physical delivery needs independent testing.
- Standalone Left and Right Control and Command identities are visible independently when held alone. Both Command sides emitted Super+x presses but no x releases. Required Left Command delivery remains unverified because native shortcuts may consume chords. Right Command retains UI behavior. The proposed suppression of unbound Right Command chords in an armed adapter was never approved or implemented.
- Option+x exposed Alt and standalone Left Alt with releases. Default Emacs iso-transl converts A-x to ×. After removing conflicting entries in the disposable process, all six injected modifiers decoded distinctly. Emacs key-translation-map is global, so changing it in a shared daemon would affect unrelated terminals. The ordinary Emacs configuration is unchanged.
- Fn+x arrived like plain x. Hyper requires independent upstream feasibility work: Fn before macOS/F-row normalization, marker isolation, ordering and repeat. No Fn carrier or marker is implemented.
- The stock kkp four-modifier baseline (kkp-super-modifier = meta, kkp-alt-modifier = alt) maps both Commands to Meta and both Controls to Control. It was proposed for disposable testing and does not satisfy the sided mapping goal.
- Stock kkp negotiates flags 5 (disambiguation and alternate keys), and its decoder ignores event-type subfields. Enabling report-all/event-type flags directly in Emacs breaks low-level readers such as read-char and read-quoted-char, which bypass input-decode-map. Releases could become duplicate commands or literal input. Native Rex support is preferred; the conditional fallback is a dedicated nested PTY speaking outer flags 31 and inner flags 5. It would need to preserve associated text, screen stacks, focus and teardown, while filtering standalone modifiers and releases. No adapter was built.
- Stage A does not pass the original full sided-input acceptance on the measured stream. Further design work cannot resolve the missing transitions. Carl's current direction is to make skhd correct and leave terminal/Emacs handling to others.

Kitty protocol reference:

https://sw.kovidgoyal.net/kitty/keyboard-protocol/

## Retained evidence and repeatable probes

Raw logs and temporary scripts are retained in the following directory. The key reproduction and conclusions are also recorded above so the handoff remains useful if temporary storage is cleared. Preserve cited evidence until Carl decides otherwise.

/private/tmp/rex-emacs-stage-a-20261219

Initial physical test and overlap follow-up:

/private/tmp/rex-emacs-stage-a-20261219/wire.log

/private/tmp/rex-emacs-stage-a-20261219/followup.log

Installed same-output and taps:

/private/tmp/rex-emacs-stage-a-20261219/installed-check.log

/private/tmp/rex-emacs-stage-a-20261219/installed-taps-verified.log

Installed opposite-side reproduction and prompted script:

/private/tmp/rex-emacs-stage-a-20261219/installed-opposite-controls.log

/private/tmp/rex-emacs-stage-a-20261219/installed-opposite-controls.py

Disposable Emacs evidence:

/private/tmp/rex-emacs-stage-a-20261219/emacs-distinct.log

Rex CLI was inside its server bundle:

/Users/carlcotner/Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/Rex Server.app/Contents/MacOS/rex

Use the local Rex skill for current session commands. No existing ordinary terminal session needs to be modified to reproduce the raw-input problem.
