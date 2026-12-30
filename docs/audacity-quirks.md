# Audacity quirks and the workarounds they forced

Audacity is a hostile dependency: it crashes on documented paths, and its
scripting pipe can silently swallow commands. Much of `rebuildap` is
workarounds, each one deliberate and each one paid for by a real failure.
This page records what went wrong and why the code looks the way it does.

Before "simplifying" any of it, read the relevant section here - several
obvious-looking cleanups have been tried and reverted.

Back to the [README](../README.md).

## Audacity cold-start race

Running `rebuildap check` across many projects uncovered an Audacity crash when
commands reached a freshly-started instance too quickly. Crash signature:

- `EXC_BAD_ACCESS / KERN_INVALID_ADDRESS` at address `0x220` (near-null pointer deref)
- Faulting module: `lib-menus.dylib`
- Process uptime at crash: **~5 seconds**
- `mod-script-pipe.so` was delivering a `Close:` command at crash time

Audacity's mod-script-pipe becomes available **earlier** than the menu
subsystem. If a command that routes through menus (notably `Close:`)
arrives during that window, the menu dispatcher dereferences a
not-yet-initialized pointer and Audacity crashes.

**Workarounds:**

1. **Readiness probe** (`audacity_present.wait_for_audacity_ready`): after
   starting or detecting Audacity, probe `GetInfo: Type=Tracks` — a
   pipe-only query that does not touch menus — with exponential backoff
   until it responds. If the probe needed retries (a proxy for cold
   start), add a short settling delay before returning so menu init can
   finish. Eliminates the cold-start (~5 s uptime) crash.

2. **Close via AppleScript Cmd-W instead of `Close:`** (via
   `audacity_present.close_owned_window`). Repeated
   `pa.do("Close:")` cycles across many projects eventually hit the same
   menu-dispatch null-deref even on a "warm" Audacity (observed: uptime
   ~327 s after a handful of open/close cycles). Sending Cmd-W via
   AppleScript routes the window close through AppKit's event dispatch
   rather than the scripting pipe's menu-command path, sidestepping the
   buggy path.

## Which window gets closed

Cmd-W closes whatever window is *frontmost*, which is not necessarily the
one `rebuildap` opened. If focus moved in the meantime — you clicked your
own project, or a dialog stole it — a blind Cmd-W would close your window,
discard unsaved work, and leave a `Save changes?` dialog that then wedges
the scripting pipe.

So `rebuildap` never closes blind. Audacity titles a saved or opened
project window with its `.aup3` stem, and `close_owned_window` closes a
window only after confirming that title is frontmost — raising it first if
focus moved. If the window is gone, or two windows share the title (every
*empty* project window is titled `Audacity`), it refuses, explains why on
stderr, and leaves everything open. A stray window costs nothing; closing
the wrong one costs your work.

For the same reason a rebuilt project's window is closed only once it has
been **saved**: closing an unsaved project raises `Save changes?`. With
`-n` / `--no-save`, or when an `.aup3` already exists, the window is left
open on purpose.

These are workarounds, not fixes — the underlying bug is in Audacity and
should be reported upstream. But together they're sufficient to run
`rebuildap` across many projects without crashes.

## Audacity running without a project window

A separate failure with the same symptom (`TimeoutError: Audacity scripting
pipe did not respond`). If Audacity is running but has **no project window** —
either no window at all, or only a dialog such as `About Audacity` — then
mod-script-pipe still creates and holds the FIFOs, accepts commands, and
never answers them. Measured on 3.7.8: a raw `GetInfo: Type=Tracks` in this
state returns a single newline instead of a response.

This state persists across runs, so every invocation failed identically until
Audacity was given a project window.

**Fix:** ordering. `assert_audacity` now runs

1. `assert_audacity_running` — process only (and, if we launched it, wait for a window)
2. `assert_audacity_window` — guarantee a project window, opening one with Cmd-N
3. `wait_for_audacity_ready` — *then* probe the pipe

Previously readiness was probed in step 1, before any project window was
guaranteed — so it waited for an answer that could not arrive. On timeout the
error now also lists the open window titles.

Two related traps, both since removed:

- **The readiness probe must not leak fds.** It used to run `pa.do()` in a
  daemon thread; on timeout that thread stayed blocked in `readline()` holding
  *both* pipes open and then consumed the *next* probe's response. One timeout
  poisoned every later probe in the process. It now talks to the FIFOs
  directly and always closes them.
- **No cheap "is the pipe listening?" pre-check.** Opening the write end with
  `O_WRONLY | O_NONBLOCK` and closing it reads to Audacity as a client
  connecting and hanging up: it ends the session and reopens both FIFOs,
  breaking the round-trip that follows. It also could not distinguish a
  healthy pipe from a project-less one, since both hold the FIFO open.

Timing on 3.7.8, from a window-less instance: the project window appears
~2.7 s after Cmd-N and the pipe starts answering at ~3.4 s, so the readiness
budget must clear that comfortably.

## Failures that used to surface as the same timeout

Three environmental problems produced an identical, uninformative timeout.
Each now reports what is actually wrong:

- **mod-script-pipe not enabled.** The FIFOs are created at Audacity startup,
  so if they never appear the module is inactive — waiting cannot help.
  `wait_for_audacity_ready` now raises `ScriptPipeUnavailableError` after a
  short grace period, naming the module and the preference to enable.
- **No Accessibility permission.** Every GUI action (activate, Cmd-N, Cmd-W,
  listing windows) goes through `osascript`, and each used to be run with its
  return code ignored — so a refused keystroke was invisible and only showed
  up as a later timeout. All of them now go through `run_osascript`, which
  reports failures on stderr and adds a hint when macOS refused assistive
  access. Note this means rebuildap needs a real, unlocked GUI login session.
- **Ambiguous window titles.** An empty project window is titled `Audacity`,
  so opening a second one adds no new *title*. New-window detection compares
  window counts as well as titles.
- **Audacity not installed, or only Audacity 4 installed.** `start_audacity`
  was `os.system('open -a "Audacity"')`, which discards the exit status - so
  `Unable to find application named 'Audacity'` was printed to the terminal by
  `open` and then ignored. The run continued into a state that could never
  succeed: 20 s waiting for a window, a Cmd-N that could not land, and 20 s
  probing a scripting pipe, ending in a `TimeoutError` traceback 52.8 s in.
  `start_audacity` now returns `(ok, stderr)` and `assert_audacity_running`
  raises `AudacityUnavailableError` immediately, naming the Audacity versions
  it can actually find. See *Audacity 4 is not a target* below.

`tests/test_audacity_present.py` covers all four by faking the environment, so no
running Audacity is required.

### Audacity never connects to the pipe

On 2026-12-30 `transpose` hung without a word from the hotkey: rebuildap was blocked
opening the to-pipe for writing, Audacity was blocked opening it for reading, no dialog
was up, and the two never met. The cause is unknown; saving, quitting and reopening
Audacity fixed it. `get_tracks`, the first thing `quantize`, `transpose` and a bare
`export` ask Audacity, now gives up after 5 s and says so.

Only the wait to *connect* is limited. Once a command is sent its reply is waited for
without limit, because Audacity dies of SIGPIPE when it answers a client that has gone.
Giving up before anything is sent carries no such risk.

Missing FIFOs are not proof of a disabled module either: Audacity deletes and recreates
both after every client, so a request right behind another can find none, or the old
ones. Both cases are retried within the 5 s.

## Projects saved by an older Audacity

Opening an `.aup3` written by an older Audacity raises a modal **"Project update
required"** dialog. Until someone acknowledges it, `OpenProject2:` never
returns, so the caller times out with nothing to distinguish it from a wedged
pipe — which made every pre-upgrade project in a batch sweep look like a
scripting failure.

A watcher now acknowledges that one dialog while the open is in flight
(`audacity_present.dismissing_upgrade_dialog`). It cannot be pre-empted, because
the dialog only appears once the command is already running; and waiting for the
timeout first would mean recovering through the abandoned-thread path, which is
documented above to eat the next call's response. Watching concurrently keeps
the command on its normal, successful path.

Two details make this safe rather than presumptuous:

- **Opening does not modify the file.** The dialog says "*Once saved*, the
  project can only be opened with Audacity version 3.7 or newer" — the
  conversion happens on save, and `check` never saves. Verified by md5: a project
  file was byte-identical after being opened with the dialog dismissed.
- **The watcher only ever touches that one dialog**, matched on its static text.
  Several modal dialogs can be stacked at once (an `Error Opening Project`
  alert, an `Applying Open Project2...` progress window), and clicking whichever
  happens to be frontmost would be the same class of mistake as a bare Cmd-W.

The dialog has **no window title** — it appears in the window list as an empty
name — so unlike everything else here it cannot be found by title. It offers
`OK` and nothing else (`AXCancelButton` is `missing value`, so Escape does
nothing), which makes acknowledging the only way past it.

Timing on 3.7.8: the dialog appears ~0.18 s after the command is sent and the
open completes ~0.03 s after it is dismissed. The 5 s per-attempt timeout was
never too tight — the whole budget was being spent waiting on a human.

## Projects that are already open

Opening a project Audacity already has open raises a different modal alert —
**`Error Opening Project`** / "`<name>` is already open in another window."
(buttons `OK` **and** `Cancel`) — which blocks `OpenProject2:` the same way.

This one is **refused, not dismissed**. Two reasons:

- **It can be pre-empted.** Audacity titles a project window with its `.aup3`
  stem, the same fact `close_owned_window` relies on, so
  `audacity_present.project_window_open` can see the condition *before* any
  command is sent — and sending the command is what raises the alert.
- **Clicking it is the one dismissal with evidence against it.** Audacity
  **exited immediately** the one time this alert was dismissed with an
  osascript click, with no crash report written. Cause unknown.

So `open_project` raises `ProjectAlreadyOpenError` and touches nothing. Check
mode reports it and moves on to the next project rather than aborting a sweep,
and deliberately skips its `close_owned_window` step — that window is not ours
to close, and it may hold edits the label files do not have.

The check runs **before `assert_audacity`**, not only inside `open_project`, so
a project that is going to be skipped costs nothing at all. An already-open
project has tracks, so it fails the empty-project probe and `assert_audacity`
answers with a Cmd-N — which would leave a stray empty window behind for every
project a sweep skips. Measured: 0.22 s and no new window, against 1.8 s and one
stray window when the check sat behind `assert_audacity`.

Running that early needs two guards (`audacity_funcs.project_already_open`):

- **`.aup3` input only.** Audio rebuilds into a *new* project and can never
  raise the alert, yet it shares its stem with the project it builds
  (`angie.opus` -> `angie.aup3`), so a stem check alone would refuse to rebuild
  whenever the old project happened to be open.
- **Only when Audacity is running.** Listing the windows of a process that does
  not exist is an osascript *error*, duly reported on stderr, so asking
  unconditionally would put a spurious failure in front of the user on every
  cold start. A stopped Audacity cannot have anything open anyway.

One blind spot remains, degrading to the old behaviour (a timeout) rather than
to anything worse, so the timeout message now names this as a likely cause:
window titles carry no path, so two same-named projects in different directories
are indistinguishable. A false positive costs a skipped project; it never opens
the wrong one. This is now known to be permanent — see below.

## What window titles can and cannot tell you

Probed directly on 3.7.8 (2026-07-18), across empty / open-saved / modified /
saved-as states, since several of the workarounds above rest on it:

- **A modified project window shows the bare stem — there is no dirty marker.**
  So `project_window_open` and `close_owned_window` do *not* go blind on a
  project with unsaved edits, which had been an open question.
- **The flip side: a title cannot tell you whether a window is safe to Cmd-W.**
  Saved and unsaved-modified look identical, and `AXModified` does not exist on
  Audacity windows (`-1728`, "can't get attribute"). Nothing can check "is this
  window dirty?" before closing it, so that safety rests entirely on flow
  construction: close only what you opened, and only after saving.
- **`AXDocument` is `missing value` in every state.** Audacity is wxWidgets and
  does not expose a document path, so there is **no** route to per-window file
  identity — neither via AX nor via `GetInfo`, whose types are only `Commands`,
  `Menus`, `Preferences`, `Tracks`, `Clips`, `Envelopes`, `Labels`, `Boxes`.
  Same-stem projects in different directories are indistinguishable *per window*
  (but see the open-files bullet below for telling which one is open).
- **But `GetInfo: Type=Menus` does surface full project *paths*** — the **Open
  Recent** submenu lists recently opened `.aup3` files as absolute-path labels.
  This is not per-window identity (it is a recency list, not "the file this
  window holds"), so it does not close the gap above: same-stem projects in
  different dirs still collide, and a project evicted from the list vanishes.
  It is enough, though, to *suggest* where the open project lives for the
  argument-less `export` — see `find_recent_project_dirs`, which returns the recent
  ``.aup3`` dirs whose stem matches and that still exist on disk. That list is
  advisory only: the export always writes into cwd, and when cwd is not the
  project's own directory it prints these candidates and refuses rather than
  auto-writing to one (which the same-stem ambiguity could get wrong). (Strict
  `json.loads` on the whole menu payload fails — some label carries an invalid
  escape — so the Open Recent section is scraped by a scoped regex.)
- **The process's open files name the open project exactly** (measured 2026-09-14).
  Audacity keeps each open project's SQLite database open - the `.aup3` plus its
  `-wal` and `-shm` sidecars - and drops all three on close, so the process's
  open-file list (`lsof -p <pid>`, or `psutil`'s `open_files()`, which is what
  `open_project_paths` uses: ~0.1 ms against ~50 ms for `lsof`) is the set of
  projects open right now, with full paths. Measured with a copy open from
  `/Volumes/SSD_4T/...` while the same-stem original sat in Open Recent: only the
  copy's path appeared. It is still a *set*, not a window-to-path map, so two
  same-stem copies open at once stay indistinguishable. `quantize` and
  `transpose` write their label file beside the open `.aup3` (since 2026-10-01;
  before, only to settle several Open Recent candidates), and refuse when two
  same-stem copies are open.
- **So the open files, not Open Recent, name the open project** (since 2026-10-01).
  `open_project_stem` takes its candidate stems from them to name the versioned
  `.txt` files (see
  [label-export.md](label-export.md#which-project-the-exported-files-are-named-after)).
  It used to intersect window titles with Open Recent, and a project missing from
  Open Recent - one opened via `OpenProject2` never gets there - dropped out,
  leaving another open project as the sole candidate to receive its labels.
- **The pipe acts on the frontmost project window** (measured 2026-07-28, 3.7.8),
  which supplies the last missing piece: the open files say which saved projects
  are open and where, and the frontmost window says which of them a command will
  touch. Two projects open with a uniquely named label track in
  each; `GetInfo: Type=Tracks` reported `chords_A` with the first in front and
  `chords_B` with the second, so it is genuinely the front window and not the
  first-opened or a fixed internal pointer. Focus was moved between the reads
  with AXRaise, so a plain window raise retargets the pipe - no click needed.
  `open_project_stem` requires the front window to be one of the candidates, even
  when there is only one, and refuses otherwise: an unsaved project in front has
  no file, and its title cannot be told apart from a dialog's.
- Saving retitles the window to the new stem.
- **An *unsaved* project built by importing audio is also titled with that
  audio's stem** — not `Audacity`. Observed 2026-07-18 running `rebuildap build
  -n song.opus`: the window came up as `song` despite never being saved. (Only an
  *empty* project window is titled `Audacity`.) So "title == stem" does **not**
  imply "a saved project on disk at that path". Both current users of that
  inference degrade safely — `project_window_open` would refuse a check as
  "already open" when the match is really an unsaved rebuild, and
  `close_owned_window` sees two identical titles and refuses as ambiguous — but
  anything new relying on the title should not assume a file exists behind it.

## Two roundings of the same instant never quite agree

Label times and the time selection reach `rebuildap` by different routes, and
**both are rounded to about six significant digits on the way**:

- label times come from `GetInfo`, which has the 3-decimal precision floor
  described in [label export](label-export.md);
- the selection comes from the Nyquist read (`_NY_SELECTION_TEMPLATE`), whose
  `~a` directive prints floats with comparable precision.

So the same underlying instant can arrive as two different numbers, differing by
one unit in the last place. Measured on 3.7.8 (2026-07-29): a region set to
`5.13097` was read back as `5.13098`.

That is normally invisible — until the selection edge *is* a label boundary,
which is exactly what the natural gesture produces. Clicking a label track makes
Audacity select `first-label-start .. last-label-end`, putting those two labels
precisely on the edges. A strict `sel_start <= t <= sel_end` then drops them, so
`transpose` and `quantize` quietly skipped the first and last label of the track
the user had just clicked — no error, no warning, just two labels left behind.
Point labels (`start == end`) are the worst case: with no width, the label has
nothing to absorb the discrepancy.

The fix is tolerance, not precision. Getting more digits out of Nyquist would
not help, because the *label* side is rounded too: an accurate selection compared
against a rounded label start fails just as readily. `_within_selection()` therefore
treats a boundary as on an edge when it is within `_SELECTION_EDGE_REL_TOL` of it,
and both scoping call sites share it.

The tolerance is **relative** because the absolute step grows with magnitude —
six significant digits is ~1e-5 at 5 s but ~1e-2 at an hour, so a fixed epsilon
would be right at one end of a project and wrong at the other. It is bounded
below by an absolute floor for times near zero, where the relative test collapses.
Tests pin both directions: the boundary cases must be included, and a label
genuinely outside the region must stay outside — a tolerance wide enough to
swallow that would silently turn a scoped run into a whole-track one.

## No time region: the refusal is the answer

`quantize` and `transpose` scope themselves to the time selection, so they have to
know whether one exists. **Audacity cannot be asked.** Every channel was measured on
2026-07-29 (3.7.8) and every one is closed:

| channel | result |
|---|---|
| `GetInfo` selection type | does not exist; unknown `Type=` values raise a modal of their own |
| `GetInfo: Type=Menus` | a **static** table - four captures across a region change *and* a full track-selection change were byte-identical |
| Selection Toolbar Start/End | custom-drawn: `AXUnknown`, no Accessibility value |
| button / menu `AXEnabled` | identical with and without a region (with `Stop` reading `false` alongside, proving the field is live) |

### How you end up with no region

Not by clicking a label track's header - that *always* selects
`first-label-start .. last-label-end` (the span the edge-tolerance fix exists for). The
state is reached by clicking **inside the track but outside any region**, e.g. past the
last label: the track stays selected and the region collapses. That is an ordinary
gesture, not an unusual one, which is why this path was hit in normal use.

What Audacity *does* do is refuse: `NyquistPrompt` with no region raises the modal
`"Nyquist Prompt" requires one or more tracks to be selected.` The wording blames track
selection, but the region is the missing thing - the same run reads the selection fine
with only label tracks selected as long as a region exists. So `resolve_selection_scope`
sends the read and treats the refusal as its answer: no region means the whole track.

### The dangerous part was never the dialog

Audacity died five times on this path in one session. The cause was the **client
process exiting while the modal was still open** - closing the FIFO reads to Audacity as
a hangup, and doing that under a modal is fatal. The dismissal itself is harmless:
measured with the process kept alive, both a hand click and a programmatic one leave
Audacity running, and the pipe then answers normally *in the same process*, with no
drain required.

That is why the recovery lives inside `resolve_selection_scope` rather than in a caller:
letting `TimeoutError` propagate would unwind the process, which is the actual bug.
Anything other than our own dialog is refused rather than clicked, and a dialog that
will not clear raises rather than quietly becoming a whole-track run - the pipe is still
wedged, so proceeding would act on a project we can no longer talk to.

## When an .aup3 changes on disk

An `.aup3` is a SQLite database — hence the `.aup3-shm` / `.aup3-wal` companions
next to an open project, and hence all three being in the `.gitignore` advice.
It runs in [WAL (write-ahead log)](https://sqlite.org/wal.html) mode: verified
`PRAGMA journal_mode = wal` on a copy, with `page_size` 65536 × `page_count`
1326 = 86,900,736 bytes, exactly the file size.

Measured on 3.7.8 (2026-07-18) by snapshotting md5, size and sidecars at every
step of open -> edit -> undo -> save-as-elsewhere -> close -> quit:

| step | md5 | size | `-wal` |
|---|---|---|---|
| before anything | `62744d9aa160` | 86,900,736 | 0 |
| project open, untouched | `62744d9aa160` | 86,900,736 | 0 |
| after `NewLabelTrack:` | **`92c1bfb1c49f`** | 86,900,736 | 131,152 |
| after `Undo:` | **`61ba21111e3a`** | 86,900,736 | 131,152 |
| after save-as **elsewhere** | **`56be671822ae`** | **86,675,456** | gone |
| after closing the window | `56be671822ae` | 86,675,456 | gone |
| after quitting Audacity | `56be671822ae` | 86,675,456 | gone |

What that actually shows, as against the plausible guess that a checkpoint on
close is responsible:

- **The main file changes the moment you edit** — not at close. Its bytes differ
  right after `NewLabelTrack:`, while its size is unchanged and the WAL has
  grown.
- **Undo does not restore it.** It changes the bytes again, to a third value.
- **Save-as *elsewhere* is what rewrites and shrinks the original**, dropping the
  `-wal` / `-shm` sidecars with it. Detaching the old database checkpoints and
  tidies it; it does not put it back the way it was.
- **Closing the window and quitting change nothing further.** The damage, such as
  it is, is already done by then.
- Merely *opening* a project is safe — byte-identical, confirmed here and in a
  separate run.

So: assume any write-touching operation dirties the file immediately, regardless
of where you later save.

This matches the upstream explanation in
[audacity#9161](https://github.com/audacity/audacity/issues/9161) — the issue
`check_label_age`'s docstring cites — which is **closed as not-planned**
(2025-08-27). A maintainer's comment there gives the cause directly, and it is
worth quoting because it is the real mechanism rather than an inference from
file bytes:

> Every edit operation you do is saved to the project file even before you press
> "Save" button, so the undo and crash recovery systems can do their work. At the
> same time, this changes the file even if the project data is intact.

It is inherent to the project format, not a bug awaiting a fix. The Audacity 4
idea floated there is a temporary copy on open, synced on close
([PR #8405](https://github.com/audacity/audacity/pull/8405), explicitly not
production-ready). So treat this as permanent behaviour to design around.

One trap for tooling: opening an `.aup3` with SQLite **read-only still creates
`-shm` and `-wal` sidecars** next to it (the main file's bytes are untouched).
A read-only inspection is therefore not a no-op on the directory.


## Audacity 4 is not a target

Audacity 4.0.0 (the Qt rewrite) **ships no `mod-script-pipe`**, so there is no
transport to drive it with. Verified three ways on a local 4.0.0 bundle:

- `find "/Applications/Audacity 4.app" -iname "mod-*"` returns nothing - there
  is no modules directory at all, only `nyquist-plug-ins/` and `PlugIns/`;
- `strings -a Contents/MacOS/audacity | grep audacity_script_pipe` returns
  nothing (the only `*script*` hits anywhere in the bundle are Qt's
  `QtQmlWorkerScript`, unrelated);
- the official 4.0.0 release notes list Macro Manager and the scripting pipe
  among the Audacity 3 features not reproduced in 4.0, alongside Time Tracks,
  Note/MIDI tracks, Mixer, VAMP and LADSPA hosting, and Play-at-speed.

This is not a "port it later" gap. Audacity 4 uses `.aup4`, converts `.aup3`
one-way and **cannot save back to `.aup3`** - so even a hypothetical scripting
interface would not let it produce the format rebuildap exists to write.
rebuildap requires Audacity 3.x, and the two install alongside each other.

Three bundle-metadata details matter, because each breaks a plausible
Audacity-3-era detection:

| | Audacity 3 | Audacity 4.0.0 |
| --- | --- | --- |
| bundle on disk | `Audacity.app` | `Audacity 4.app` |
| `CFBundleName` | `Audacity` | `Audacity` |
| `CFBundleIdentifier` | `org.audacityteam.audacity` | `org.audacityteam.audacity4` |
| `CFBundleExecutable` | `Audacity` | `audacity` (lowercase) |

- `open -a "Audacity"` matches the bundle *filename*, so it misses
  `Audacity 4.app` and exits 1. Which is the behaviour we want - but it has to
  be *noticed*.
- `osascript -e 'tell application "Audacity" to activate'` fails fast with
  `Can't get application "Audacity". (-1728)`. Measured at 0.1 s: it does
  **not** hang, and does not raise a "Where is Audacity?" chooser, so it was
  never the cause of the long run above.
- A running Audacity 4's process name is lowercase `audacity`, so
  `is_audacity_running`'s case-sensitive `"Audacity" in name` test reports it
  as not running. Left as is deliberately: it means an Audacity 4 in front of
  you is correctly treated as "no usable Audacity", and if a 3.x is installed
  it is launched alongside.

`find_audacity_installs` reads `Info.plist` from every `.app` in `/Applications`
and `~/Applications` and keeps the ones whose bundle id starts with
`org.audacityteam.audacity`. It identifies by bundle id, never by name, because
Audacity 4 also calls itself `Audacity` in `CFBundleName`.

The scan is **diagnostic only**. Nothing decides whether to run on its result,
and `unsupported_audacity_hint` returns `None` when the scan finds nothing -
"I could not see it" is not evidence of the wrong version. An Audacity 3
installed somewhere unusual therefore costs a vaguer error message, never a
refusal to run.

One consequence worth knowing when reproducing this: the FIFOs in `/tmp`
outlive the Audacity that created them. With Audacity 3 uninstalled, its stale
`audacity_script_pipe.*` files make `script_pipe_exists()` true, so the failure
lands in the *timeout* branch rather than the "module disabled" branch. Both
branches now append the version hint when there is one.
