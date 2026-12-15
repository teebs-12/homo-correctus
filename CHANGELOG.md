# Changelog

## 0.15.3 (15 Dec 2026)

- Clearer title in ReaPack.

## 0.15.2 (15 Dec 2026)

- Shift+drag scrolls the waveform view by hand, like middle-drag and Opt/Alt+drag, in the ruler and the waveforms.

## 0.15.1: first public release (15 Dec 2026)

Free and open source (MIT licence).

- Lines up doubles, backing vocals and harmonies to a guide vocal, gently by default.
- No stretch markers or stretch algorithm: the singer's own audio is kept, and timing moves only at tiny joins (a single vibration of the voice at a time in sung notes, inside "s" / "sh" / "f" sounds, or in gaps). The result is a new take; the original is never changed.
- Spot fixes on a selected phrase, heard in a preview first, with A/B, Apply and Cancel.
- Soften "s": turns down harsh "s" sounds that stack up when vocals are doubled.
- Several tracks per project, with an "Aligned in this project" list to come back to earlier guides. Work is saved with the takes and follows REAPER's undo.
- Solo the guide and its takes; Align lights green while the alignment is on.
- Space, Return, the mouse wheel and Cmd+Z / Ctrl+Z work as in REAPER.
