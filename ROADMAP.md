# Bang On Editor — status and what's left

Bang On Entertainment's own AI video editor: a native Mac app. Feed it footage, tell it what you want in
plain English, get a clean edit back, then fine-tune it yourself on a real timeline.

Last updated: 4 December 2026.

## How to build and run

Needs: macOS 14+, Xcode command-line tools, `ffmpeg`, `whisper-cli` (whisper.cpp) with the model
`ggml-small.en.bin`, and the `claude` CLI (Codex CLI is the fallback for the AI parts).

```bash
swift build                                   # engine, CLI and app
swift test                                    # 29 tests
bash scripts/make-app.sh                      # packages ~/Applications/Bang On Editor.app
.build/debug/boe analyze clip.MP4 --project out/          # cut a clip from the command line
.build/debug/boe chat out/project.json "make it punchier"  # plain-English edit from the command line
.build/debug/boe assemble out/ a.MP4 b.MP4 c.MP4         # many clips → one edit (takes matched, story order)
```

On an exFAT drive, build with `--scratch-path ~/Library/Caches/BangOnEditor/build` (exFAT breaks SwiftPM).

## Layout

| Part | What it is |
|---|---|
| `Sources/CutEngine` | Everything that decides the edit; no UI. Shared by the app and the CLI. |
| `Sources/boe` | Command-line tool, used to test the engine on real footage. |
| `Sources/BangOnEditor` | The SwiftUI app: player, timeline, side panel (Ask / Clips / Cuts / Transcript). |
| `Tests/CutEngineTests` | Rules the editor relies on, on synthetic takes. |
| `Projects/` (not in git) | Per-project folders: `project.json`, `chat.json`, analysis cache. Footage-derived, kept local. |

Key ideas, so nobody undoes them by accident:
- **Cut points come from the measured audio**, never from Whisper's word times. Whisper's word edges lag
  0.2–0.3 s into the next word after a pause; word cuts snap into the nearest measured pause
  (`ProjectEditor.edge`). Whisper DTW timing and Apple's SpeechAnalyzer were tried and were no better.
- **Every edit is a decision on the source** (removed / restored / split), layered over the automatic cut
  and re-planned deterministically, so changing pacing never throws away hand edits.
- **The AI never edits directly.** It returns operations by word number; the engine checks them, applies
  them as one undo step, and refuses ones that don't exist. Changes that would remove more than half the
  edit are held as suggestions.

## Done

### Stage 1 — clean cut of one clip (built and tested 4 Dec 2026, ~20 min, ~37% of a Pro 5-hour window)
- Import a clip; local transcription (whisper.cpp); loudness map of the audio.
- Removes silences and trims pauses to a pacing (Natural / Tight / Punchy).
- AI finds false starts, repeated takes and off-script chatter, with a repeated-line rule as backup.
- Timeline with picture, waveform and edit points; trim, split, delete, restore; transcript editing.
- Undo/redo; project saved and reopened; frame-accurate; 4K HEVC / ProRes export; OTIO for Resolve/Premiere
  with the camera's timecode.
- Tested on `FX3_20261107_7580.MP4`: 0 cuts on sound, 0 clipped words at every pacing; export A/V in sync.

### Stage 2 — plain-English editing (built and tested 4 Dec 2026, ~19 min, ~38% of a Pro 5-hour window)
- **Ask** tab: type what you want in your own words ("lose the irony joke", "bring that back",
  "make it punchier", "undo that", "take me to the trampoline bit").
- "This" means the selected words or clip, otherwise the playhead.
- Questions ("what would make the opening stronger?") get an opinion plus a suggestion with **Apply**;
  nothing changes until you agree.
- Asks one question with buttons only when what you named matches more than one place ("cut the stat").
- Each change: one undo step, a plain summary, **Play it** (plays from 2 s before) and **Undo**.
- Conversation saved per project (`chat.json`).

### Stage 3 — all your footage (built and tested 4 Dec 2026, ~18 min, 28% of a Pro 5-hour window)
- **New Project from Clips…** (⌘I) takes many files at once; **Add Clips…** (⌘⇧I) or drag-and-drop adds to an
  open project. Each clip is transcribed in turn and joins the edit as soon as it's done.
- Clips go in **story order by camera timecode** (file name when there's none). Clips of a different shape or
  frame rate (e.g. a vertical phone clip in a 4K landscape shoot) are left out, with the reason, and can be put back.
- **Takes across clips:** the same line said in several clips is matched (in-order alignment of lines, so
  similar-but-different script lines don't merge). The best take is picked (most complete, later, keeps the
  same take as the line before) with a reason; the others are listed as "Other take used".
- **Clips tab:** each clip with its timecode, how much is used, first words, Go to, Leave out / Put back,
  move up/down; a takes list with a button per take, and "Match again". Your picks survive re-matching.
- Timeline marks every change of source clip with an orange line. Transcript and Cuts cover all clips.
- **Ask works across clips:** "use the first take of the YouTube line", "go back to the more complete take",
  "put the second clip first", "leave out the vertical clip". Words are numbered across the whole story.
- Stage 1 and 2 projects still open (they're converted on load).
- Tested on Episode 2 Scene 7 (4 clips: ordered 7.3 → 7 → 7.5, 7.6 vertical left out, 2:51 edit, no
  overlaps) and on the FX3 clip split into two takes (take matched, switched in the app and by asking).

### Stage 4 — multicam (built and tested 4 Dec 2026, ~18 min, 16% of a Pro 5-hour window)
- Import several cameras together (New Project from Clips, or select them in Finder → Open With). Every
  clip's sound is measured first; cameras that recorded the same moment are **synced by their sound**
  (FFT cross-correlation of the loudness, then sample-accurate on the raw audio) and become one multicam.
- The camera with the clearest sound carries the sound and transcript; only it is transcribed (saves time).
- **Auto-cut to whoever is speaking:** Apple Vision reads faces and lips 10×/s in every angle; each line of
  the conversation votes for the angle where a mouth moves most, and the whole sequence is chosen at once
  (Viterbi) so a lone "yeah" doesn't cut but a run of short lines does. Big single jumps (a can or a hand
  over the mouth) are capped so drinking doesn't read as talking.
- Changing angle never changes the sound. Keys **1–9** switch the shot under the playhead, **0** hands it back
  to automatic; Clips tab shows each camera (offset, people in shot, match) with Show here / Automatic here /
  Sync again; or ask ("stay on the two-shot while he says…"). Timeline colours and labels shots by camera.
- Export: the picture comes from the chosen angle, the sound from the sound camera (movie and OTIO).
- Tested: `cam 1`/`cam 2` (OS Pod, 1:52, 720p): synced at 0.000 s, 2 and 3 people found, 5 automatic cuts,
  imported, switched and undone in the app. Pod Plus 1/2 excerpts (4K): synced at 224.94 s.

### Not yet signed off by the owner
Stages 1–4 still need to be tried on the owner's own clips. Known gaps:
- In-app Export button not clicked in testing (export engine tested via the CLI).
- OTIO import into Resolve not yet tried.
- Cuts in the middle of a sentence (no pause nearby) can still clip a syllable.
- The Apply button wasn't clicked in automated testing (the same apply path was tested by typing "yeah do that").
- Undo history is lost when the app quits.
- The CLI's "words partly cut" warning uses Whisper's times and can raise false alarms.
- Stage 3: Scene 7's clips are different set-ups, not repeat takes, so real take-choosing has only been
  tested on a split clip. Needs a shoot with genuine repeated takes.
- When the shorter take of a line is chosen, words only in the longer take are lost (the AI warns about it).
- If a line is repeated inside one clip, the last delivery is always kept (no choice between them yet).
- The AI can say it "brought back" a word that the engine keeps out (a sub-half-second stray fragment).
- Whisper sometimes invents text on noise (e.g. "What?" ×21); such lines can confuse matching.
- No script import yet (planned in Stage 3, moved later): the order comes from the clips.
- Clips are analysed one after another; hours of footage will be slow (Stage 9).
- Stage 4 fixes (same day): lips read at full resolution (up to 1280 wide); faces scaled on the GPU and all
  cameras read in parallel (4K: 16 min of footage in 2.6 min at 10 frames/s, was 3 min at 4 frames/s);
  camera-mic loudness used as a second speaker cue when the cameras have their own mics; long answers get
  short reaction cutaways (widest shot first); "Use for sound" picks the sound camera and carries every
  edit over to its timing.
- Speaker choice is still not perfect (lip reading is noisy); a 76-minute two-camera 4K shoot still takes
  ~25 min to read — proxies (Stage 9) are the real fix.
- The mic cue is untested on real footage: both test pairs had identical sound on each camera.
- "Use for sound" is tested in the engine, not yet clicked in the app; asking for it isn't supported yet.
- A separate audio recorder (sound-only file) isn't supported yet — needs a sample file.

## What's left

Sizes are relative to Stages 1–2 (each ≈ 20 min of build time and ≈ 37% of a Pro 5-hour window).
Total ≈ 14–17 units, plus ~30% for fixes from the owner's testing. Each stage ends with the owner
signing it off on real footage.

| # | Stage | What it adds | Size |
|---|---|---|---|
| 3 ✅ | **All your footage** | Many clips per project (bins); transcribes all of them; picks the best take of each line across takes and days; assembles the story; script import to cut against | 2× |
| 4 ✅ | **Multicam** | Sync angles by their audio (and timecode when present); auto-cut to whoever is speaking; switch angles on the timeline and by asking ("stay on the wide here") | 2–3× |
| 5 ✅ | **Proper timeline** | Multiple video and audio tracks; B-roll on V2; move/ripple/roll edits; J and L cuts; transitions; markers | 2× |
| 6 ✅ | **Original graphics** | Titles, lower thirds, animated stats and callouts built from scratch for each request (HyperFrames/GSAP from HyperCut), rendered and placed on the timeline, editable afterwards | 2–3× |
| 7 | **Sound and captions** | Music with ducking under speech, broadcast loudness, sound effects, caption generation and styling | 1.5× |
| 8 | **Style and references** | "Cut it like this video": analyse a reference's pacing, shot length and graphics style and apply it | 1.5× |
| 9 | **Real-world scale** | Hours of 4K; proxies for smooth playback; background analysis; crash safety and project versions; speed and memory | 2× |

### Stage 5 done: proper timeline
- **B-roll on V2**, pinned to a moment of the main footage, so it moves with every later edit (and drops off if its moment is cut). Timeline ▸ Add B-roll at Playhead… (⌘⇧B), drag in the V2 lane to move, ⌫ to remove. Ask: "put clip 3 over words 40–55".
- **Dissolves** at any cut (⌘T toggles 0.5 s at the nearest cut; Ask: "dissolve 1 s at word 120"). Drawn as a bow-tie on the cut.
- **J and L cuts**: ⌥⌘[ sound earlier, ⌥⌘] sound later, 0.25 s a press; cyan line on A1 shows the sound's own edge. Ask: "let his voice start half a second before the cut".
- **Markers**: M at the playhead or by asking; red flags on the ruler, exported to OTIO.
- Dissolves and J/L use the footage outside each cut, so the timeline length never changes; both are clamped to what the files actually have.
- Export: the movie renders all of it; the .otio carries V1 with SMPTE dissolves, V2 B-roll, A1 with J/L offsets, and markers.
- 4 new tests (33 in total).

**Not done / gaps**
- Roll and slip edits as separate tools: the edit model keeps source decisions, so trimming either side of a cut already does a roll's job; a dedicated roll/slip drag is left for later.
- Dip-to-black transitions and B-roll sound (B-roll is silent by default; volume field exists, no UI).
- The .otio hasn't been opened in Resolve/Premiere yet; check it before relying on it.
- B-roll is placed full-frame (scaled to fit); no picture-in-picture or position controls.

### Stage 6 done: original graphics
- Five graphic kinds, drawn natively (Core Animation): **title**, **lower third**, **callout**, **stat** (the number counts up, keeping "$", "%", decimals and commas), **quote** (darkens the frame behind it).
- Each has a place (9 positions), a motion (fade, rise, slide, pop, wipe), a length and an accent colour; all start from the project's **brand** (font, text colour, accent; default Avenir Next, white, #F5B700).
- Pinned to a moment of the footage like B-roll, so they move with the edit. New **G lane** above V2: click to select, drag to move, ⌫ to remove. Selecting one opens an editor at the top of the side panel (kind, text, second line, place, motion, length, accent).
- Timeline ▸ Add Graphic at Playhead ▸ (kind). Ask: "lower third for Raphae, host of OSPOD when he first talks", "put 100% commitment up as a stat", "make g2 slide in from the right", "brand font Futura, accent #E63946".
- The same layers play over the preview (in sync with the player) and are burnt into the export, so what you see is what renders.
- The .otio gets a yellow ranged marker per graphic (kind and text), since OTIO can't carry them.
- Fixed on the way: with graphics on, Apple's burn-in drew untouched shots as white; shots are now always composited when graphics are present.
- 2 new tests (35 in total).

**Not done / gaps**
- Graphics are designed from a set of five layouts with parameters, not freely generated designs per request (the HyperFrames/HTML route). That route needs a headless browser renderer and alpha video; worth adding later for one-off designs.
- No alpha (ProRes 4444) export of graphics for Resolve/Premiere yet; they only exist burnt into the movie.
- Only the brand's font family; no logo, image or per-graphic font.
- Long text wraps but isn't shrunk to fit; very long lower thirds get wide.

### Stage 7 plan (next): sound and captions
1. Music bed with ducking under speech; broadcast loudness (−14/−16 LUFS) on export.
2. Sound effects placed by asking.
3. Captions from the transcript (word-timed), styled from the brand, burnt in or exported as SRT.

### Biggest risks
1. "High-end" is taste, not a feature: it needs tuning on real footage over weeks, after the build.
2. Multicam sync fails in some conditions (no scratch audio, drift on long takes, loud rooms).
3. Graphics quality needs several rounds of feedback.
4. Everything so far ran on a 97-second clip; long shoots will surface speed and memory problems.

## Cost so far (Pro plan)
| | Wall time | 5-hour window | Weekly |
|---|---|---|---|
| Stage 1 | ~20 min | ~37% | ~5% |
| Stage 2 | ~19 min | 38% (48→86%) | 5% (7→12%) |
| Stage 3 | ~18 min | 28% (0→28%) | 3% (14→17%) |
| Stage 4 | ~18 min | 16% (28→44%) | 2% (17→19%) |
| Stage 4 fixes | ~15 min of work (plus an SSD disconnect) | 4% (44→48%) | 1% (19→20%) |
| Stage 5 | ~10 min | 10% (48→58%) | 1% (20→21%) |
| Stage 6 | ~10 min | 8% (58→66%) | 1% (21→22%) |
