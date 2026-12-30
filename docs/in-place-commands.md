# Changing label tracks in place: quantize and transpose

`quantize` and `transpose` edit a label track inside the open Audacity project and
update its versioned `.txt` in the same run, so the project and the source of truth
never drift apart. This page covers what they act on, how they decide, and when they
refuse. Back to the [README](../README.md).

## What both commands have in common

- **They act on the frontmost project.** The scripting pipe targets the project window
  in front, so with several projects open, bring the one you mean to the front first.
  How the project is identified is in
  [Exporting label tracks](label-export.md#which-project-the-exported-files-are-named-after).
- **Exactly one label track must be selected.** It is the track that gets rewritten.
  None or several selected is a refusal, because the swap removes whatever is selected.
- **The track keeps its place.** The new content is imported as a fresh track, the old
  one removed, and the new one moved back to the row the old one held and reselected.
- **File and track come from the same content.** The result is written to
  `<track>_<stem>.txt` and imported from those same labels, so the two agree by
  construction; nothing is read back from Audacity. (Both import them at full
  precision and write the file with Audacity's usual 6 decimals - see
  [quantize: exact label times](#quantize-exact-label-times).)
- **Nothing changes, nothing is touched.** If the result equals the track's current
  content, the project is left byte-identical (no mtime bump, no undo entry), and the
  `.txt` is rewritten only when it differs from what the file already holds.
- **The `.txt` is written immediately.** Undoing in Audacity afterwards reverts the
  track, not the file. That is what git is for, and `check` names label files that are
  not committed.

## The time selection decides the scope

Both commands work on the **whole track** unless a time region is selected:

| Selection | Scope |
|---|---|
| a time region | only the part of the track inside it |
| no region, or a bare cursor | the whole track |
| any, with `-f` | the whole track, and the selection is not even read |

Clicking a label track's header selects exactly the span from its first label's start
to its last label's end. Clicking inside the track past its last label selects the
track with no region, which means the whole track.

The two commands draw the line differently, because they change different things:

- **`quantize` scopes per boundary.** A label start or end is snapped when its
  original position lies inside the region. A label straddling the region's edge gets
  only its inside boundary snapped.
- **`transpose` scopes per label, by its start.** A chord belongs to its onset, so a
  label whose start lies inside the region is transposed whole, and one starting
  before it is left alone even if it reaches into it.

Labels sitting exactly on the region's edges count as inside. Audacity rounds label
times and the selection independently, so an exact comparison would drop them; see
[Two roundings of the same instant never quite agree](audacity-quirks.md#two-roundings-of-the-same-instant-never-quite-agree).
Why "no region" needs no special gesture - Audacity refuses to report a selection
that does not exist, and rebuildap takes the refusal as the answer - is in
[No time region: the refusal is the answer](audacity-quirks.md#no-time-region-the-refusal-is-the-answer).

## quantize: which beats track is the grid

`rebuildap quantize [BEATS_TRACK]` snaps the selected track onto the grid of a beats
label track in the same project. The snapping itself is done by
[quantize_labels](https://github.com/bwagner/quantize_labels), which must be on your
`$PATH`.

The reference track is chosen in this order:

1. **A name on the command line** wins: `rebuildap quantize beats_half`. It must match a
   label track's name exactly.
2. Otherwise, the label tracks whose name starts with `beat` (case-insensitive) are
   candidates. **A sole candidate** is used wherever it sits.
3. **Several candidates:** the **nearest one below the selected track** is used, and
   rebuildap says so on stderr:

   ```
   Using beats track 'beats', the nearest below 'chords' (passed over: beats_half).
   ```

4. Several candidates and **none below** the selected track, or no candidate at all, or
   the selected track being the only candidate: it refuses.

The idea behind rule 3: beats tracks are a quantizing technicality, so they live under
the tracks you actually practice with. Stacked at the bottom, their order is the
precedence - drag the one you want to the top of that stack. This is also the only way
to choose from a keyboard shortcut, which cannot pass a name. Because the quantized
track is put back in its own row, repeated runs keep choosing the same reference.

Every outcome names the grid it used, chosen or not:

```
Quantized label track 'chords' to 'beats':
  /path/to/project/chords_<stem>.txt
```

## quantize: exact label times

Audacity's scripting interface reports label times rounded to six significant digits:
steps of 1 ms at 100 s (about 22 samples), 10 ms past 1000 s. Snapping to those would
put a label a few samples off its beat, and a label a few samples off would look
"already quantized". So `quantize` reads the exact times from the project's `.aup3` -
the file Audacity has open, unsaved edits included - and snaps to them exactly.

- **Checked against Audacity.** The times read from the file must round to what
  Audacity reports, track for track and label for label. If they do not, or the file
  cannot be read, or the open file is unknown (never saved, or two open copies with the
  same name), `quantize` works from Audacity's rounded times and says so on stderr, so a
  keyboard shortcut shows it:

  ```
  Label times read via GetInfo, exact only to 6 significant digits, 1 ms at 100 s (<reason>); 'already quantized' means only to that precision.
  ```

  A run like that cannot tell an exact time in the `.txt` from its rounding, so it
  leaves a `.txt` alone whose times round to what it read, instead of "correcting" it
  to rounded times.

- **"Already quantized" means within 1 microsecond.** The versioned `.txt` keeps 6
  decimals, so a track imported from it sits up to half a microsecond off the exact
  beat; that counts as on the grid.
- **One extra undo step, sometimes.** Audacity writes the `.aup3` only when it records
  an undo step, and re-importing a track records none. Moving the track back to its row
  does; when it is already the bottom row, `quantize` re-sets its last label to its own
  text so the file catches up. Undoing that step changes nothing visible.

## transpose: spelling and text that is not a chord

`rebuildap transpose SEMITONES` transposes the chords in the selected track by
`SEMITONES` half steps; a negative number goes down. Label times are never touched.

- **Times survive exactly.** The track is re-imported, so its times are read from the
  `.aup3` the same way `quantize` reads them. When that read falls back to Audacity's
  rounded times, the `.txt` keeps its own exact times wherever they round to the ones
  read, and only the texts change; the project itself then gets the rounded times.
- **Flats by default**, `-s` / `--sharps` for sharps. Every outcome names the spelling
  it used. So `transpose 0` is not a no-op on a sharp-spelled track: it respells it
  with flats.
- **Text that is not a chord is left exactly as it is, and reported** - section markers
  like `Guitar Solo`, `N.C.`, lyric cues. Up to eight are named, then a count of the
  rest. Empty labels are left alone silently.
- **Hyphen-joined sequences** such as `A-B-C#` are left alone and reported too: a hyphen
  cannot separate chords without breaking minor notation like `F#-7`, which *is*
  transposed.
- It is **cumulative**: running it twice transposes twice. `quantize` running twice
  changes nothing the second time.

## Where the .txt is written

The label file goes into **the project's own directory**, wherever you run the command
from:

1. **The directory of the `.aup3` Audacity has open.** Audacity keeps an open
   project's database file open, which names its exact path
   ([how that was measured](audacity-quirks.md#what-window-titles-can-and-cannot-tell-you)).
   This wins over everything else: a project in no Open Recent list (opened by a
   script) is found, and running from `batch01/<song>` while a same-named copy on
   another disk is the one open writes beside the copy, not into `batch01`.
2. With nothing of that name held open - an unsaved project - **the current
   directory**, if it holds the project (its `<stem>.aup3` or any `*_<stem>.txt`).
3. Otherwise, the directory of the `<stem>.aup3` in Audacity's **Open Recent** menu.

The directory is settled **before** the project is touched, so a location that cannot
be determined is a clean refusal rather than a changed track with no file to show for
it.

## When they refuse

A refusal changes nothing, explains itself, and **exits with status 1** - so a keyboard
shortcut reports it as failed, not "ok". They refuse when:

- **There is nothing to work on**: Audacity is not running, no window is open, or the
  frontmost project is empty or has no label tracks. The message names the command,
  e.g. "The frontmost Audacity project is empty; nothing to quantize."
- **The frontmost window is not an open saved project** - a dialog, or an unsaved
  project, in front - even when only one saved project is open.
- **Not exactly one label track** is selected.
- **`quantize` cannot settle on a beats track** (see the rules above).
- **Two projects with the same name are open** at once: which one is in front cannot
  be told from the open files, so neither is written to.
- **The project's directory is unknown** - nothing of that name open, and it is not in
  Open Recent - or **ambiguous**: several directories with that name in Open Recent.
- **Audacity does not connect to its scripting pipe** within 5 seconds. Save, quit and
  reopen Audacity.
- **The selection cannot be read.** The message points at `-f`, which skips the read.

A bare `rebuildap export` differs on the first point: with nothing to export it says so
and exits with status 0, since there it is a conclusion rather than a failed request.
