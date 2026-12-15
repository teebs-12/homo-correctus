# Homo Correctus

**ho·mo** *(Latin)*: human.
**ho·mo-** *(Greek)*: same.

**REAPER script: align vocal takes. Line up doubles, backing vocals and harmonies to a guide vocal, and keep them human.**

Free and open source (MIT licence). An alternative to paid vocal alignment tools such as VocAlign and Revoice Pro, made for REAPER.

## What it does
You've sung a double or a harmony and it drifts from the lead. Homo Correctus lines it up to the lead (the "guide"). It's gentle by default, so the take still breathes like a real performance instead of sounding glued on.

## Why it sounds natural
Homo Correctus is the more musical successor to my earlier script, [Alignus Sapiens](https://github.com/teebs-12/alignus-sapiens). Alignus uses REAPER's stretch markers, and stretching a voice can warble held notes and smear consonants.

Homo Correctus **doesn't use stretch markers or any stretch algorithm**:
- The singer's own audio is kept untouched. Timing is moved only at tiny joins: a single vibration of the voice at a time in sung notes, inside "s", "sh" and "f" sounds, or in the gaps between words.
- The result is a new take on the same item. Your original take is never changed, and you can switch back any time.

## Features
- **Gentle by default:** tighter or looser in Settings.
- **Spot fixes:** select a phrase that's still off and pull it tighter. Hear it in a preview first, compare **A/B**, then **Apply** or **Cancel**.
- **Soften "s":** turns down harsh "s" sounds that stack up when vocals are doubled.
- **Several tracks:** align as many doubles and harmonies as you like to one guide, move on to the next guide, and come back later from the "Aligned in this project" list. Your work is saved with the takes.
- **Solo** the guide and its takes with one click.
- **Feels like REAPER:** Space, Return, the mouse wheel, Cmd+Z / Ctrl+Z and REAPER's own undo all work as you'd expect.

## Install
Requires REAPER 6.20 or later and ReaImGui 0.10 or later.

**With [ReaPack](https://reapack.com)** (later updates arrive with Extensions → ReaPack → Synchronize packages):
1. **Extensions → ReaPack → Import repositories…**, paste
   `https://github.com/teebs-12/homo-correctus/raw/main/index.xml` and click OK.
2. **Extensions → ReaPack → Browse packages**: install **ReaImGui** (if you don't have it yet) and **Homo Correctus**, then click Apply. Restart REAPER if ReaImGui was new.
3. Run **"Script: HomoCorrectus.lua"** from the action list (type `homo` in its filter). Give it a shortcut or a toolbar button if you like.

**By hand:** copy `HomoCorrectus.lua` and the `lib` folder to a folder in REAPER's `Scripts` folder (on macOS `~/Library/Application Support/REAPER/Scripts/`, on Windows `%APPDATA%\REAPER\Scripts\`). Then **Actions → Show action list → New action… → Load ReaScript…** and pick `HomoCorrectus.lua`.

## How to use
1. Select the lead / guide vocal track.
2. Run **Homo Correctus**. The track under the guide is ticked; tick any others.
3. Click **Align** (it lights green when it's on), then play and listen.
4. Fix any spots that are still off, then **Apply**.

Hover over any button for a short explanation; the **(?)** above the waveforms lists the mouse, keys and colours.

## For developers
- `tests/run.sh` runs the tests outside REAPER (plain Lua 5.4).
- `tools/install_local.sh` copies the script into REAPER's Scripts folder on a Mac.
- `tools/make_index.py` writes the ReaPack `index.xml` after a release is pushed.

## Licence
MIT: free to use, change and share, also in commercial work. See [LICENSE](LICENSE).

*VocAlign and Revoice Pro are trademarks of Synchro Arts. Homo Correctus is not affiliated with them.*
