# Physical Fn as Emacs Hyper in Rex

Proposed follow-on to [REX_EMACS_MODIFIERS_DESIGN.md](REX_EMACS_MODIFIERS_DESIGN.md), 2026-12-20. No programming authorized. The initial five-modifier profile does not depend on Hyper. Physical Fn maps to Hyper (`H-`, Kitty bit 16); example `H-x` is `\x1b[120;17u`. A missing marker release cannot be detected by aggregate wire modifier flags. Native support is preferred.

## Fn handling before macOS normalization

Verified `main.zig:seizeInputCallback` forwards Apple Top Case page `0xFF` directly to virtual HID before tap/hold/app selection; its F-row branch reads `apple_top_case_state` usage `0x03` and `translateFRow` maps F1–F12 using the Fn preference. MacOS may independently reinterpret Fn+arrows/delete/return and intercept Globe shortcuts. Test these on the actual keyboard; SecondaryFn alone cannot identify physical Fn.

Hyper feasibility must probe F24 behavior before considering grabber changes: press/hold/release in Kitty and legacy terminals, palette/search, other panes and ordinary Rex UI. Determine whether Rex can consume/swallow the marker outside the authorized terminal and whether actual focused pane and palette state are exposed.

The public API documents session focused-block resolution but no verified real-time Mac UI destination hook. An asynchronous focus query, expiring pane lease or Unix-socket notification is insufficient to make marker emission atomic with pane switching. Gate production Fn transport on synchronous Rex-side context-aware consumption or an equivalent destination-bound mechanism that prevents a stray marker from reaching other panes/apps. If unavailable, restrict F24 to an isolated disposable test and report Hyper unsupported in working use. Do not design a general upstream pane-lease IPC as a substitute for this proof.

Only if the raw-reader probe verifies a distinct held key marker (candidate F24, page `0x07` usage `0x73`) and native support is absent, trial profile-scoped translation of physical `0xFF:0x03` before vendor forwarding. Keep physical Fn state privately, suppress exported vendor Fn for the owned chord, and export marker down/up via source-owned aggregation. For the initial marker trial, restrict eligibility to the verified eager, unbuffered, non-layer rules (`hold_on_other_key_press: on`, `permissive_hold: off` for reachable slots) and reject buffering configurations at activation/reload. Under that precondition the synthetic marker bypasses the remap table and `TapHold.feed`, so Fn alone never commits pending Caps/Tab holds.

For any future buffered/permissive policy, queue marker transitions in FIFO order alongside pending base events without triggering hold commit, retaining provenance through replay; implement and verify that separately before enablement. A later marker must not overtake a buffered key-down, and a marker release must not precede replay of a key pressed while held.

Only the actual base-key down triggers existing `hold_on_other_key_press` logic; verify both marker and resolved hold precede that key. Test Caps/Tab→Fn→x, Fn→Caps/Tab→x, first/last release, Fn alone with Caps/Tab tap, both marker/base order permutations (including Fn up before buffered x up, and Fn down after buffered x down), and reject ambiguous order. Affected eager rules must remain unbuffered. Latch each F-row destination on key-down, bypass media translation for captured Fn+function chords, preserve bare F-row preference, and release original destination on Fn-first release, focus/preference change or teardown.

F24 is a normal HID key. Ignore marker event-type 2 repeats (no retoggle or extra owner), treat repeated/duplicate down idempotently, and never infer held state from a repeat in an unknown epoch. Suppressing duplicate HID down does not prevent macOS auto-repeat. Test holding F24 past InitialKeyRepeat, subsequent base-key autorepeat and Press-and-Hold behavior, marker release timing and repeat theft. Reject missing/late up, reordered frames and any unproven marker lifecycle.

Test physical Fn+letters/arrows/Delete/Return, Fn+F1–F12 in both preference modes, real F24 collision, rapid pane/palette/shell/app switches, and neutral rearm after sleep or disconnect. Preserve normal Globe/media behavior outside the profile. No Rex credentials/input stream in privileged IPC and no second exclusive keyboard owner.

## Additional gates

An upstream Left Command marker, if proposed, requires equivalent destination isolation, repeat, ownership, ordering and lifecycle guarantees, distinct marker identity from Fn, and preservation of the original page-7 TapHold semantics. Keep live marker changes behind explicit implementation authorization and guarded trials.
