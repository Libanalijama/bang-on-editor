# Bang On Editor — status and what's left

Bang On Entertainment's own AI video editor: a native Mac app. Feed it footage, tell it what you want in
plain English, get a clean edit back, then fine-tune it yourself on a real timeline.

Last updated: 4 December 2026.

## How to build and run

Needs: macOS 14+, Xcode command-line tools, `ffmpeg`, `whisper-cli` (whisper.cpp) with the model
`ggml-small.en.bin`, and the `claude` CLI (Codex CLI is the fallback for the AI parts).

```bash
swift build                                   # engine, CLI and app
swift test                                    # 21 tests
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

### Not yet signed off by the owner
Stages 1–3 still need to be tried on the owner's own clips. Known gaps:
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

## What's left

Sizes are relative to Stages 1–2 (each ≈ 20 min of build time and ≈ 37% of a Pro 5-hour window).
Total ≈ 14–17 units, plus ~30% for fixes from the owner's testing. Each stage ends with the owner
signing it off on real footage.

| # | Stage | What it adds | Size |
|---|---|---|---|
| 3 ✅ | **All your footage** | Many clips per project (bins); transcribes all of them; picks the best take of each line across takes and days; assembles the story; script import to cut against | 2× |
| 4 | **Multicam** | Sync angles by their audio (and timecode when present); auto-cut to whoever is speaking; switch angles on the timeline and by asking ("stay on the wide here") | 2–3× |
| 5 | **Proper timeline** | Multiple video and audio tracks; B-roll on V2; move/ripple/roll edits; J and L cuts; transitions; markers | 2× |
| 6 | **Original graphics** | Titles, lower thirds, animated stats and callouts built from scratch for each request (HyperFrames/GSAP from HyperCut), rendered and placed on the timeline, editable afterwards | 2–3× |
| 7 | **Sound and captions** | Music with ducking under speech, broadcast loudness, sound effects, caption generation and styling | 1.5× |
| 8 | **Style and references** | "Cut it like this video": analyse a reference's pacing, shot length and graphics style and apply it | 1.5× |
| 9 | **Real-world scale** | Hours of 4K; proxies for smooth playback; background analysis; crash safety and project versions; speed and memory | 2× |

### Stage 4 plan (next): multicam
1. Group angles of the same moment: audio sync (cross-correlation of the loudness envelopes), timecode when present.
2. One multicam clip per group; the story edit is cut on the synced group, not on one camera.
3. Auto-switch to whoever is speaking (loudness per camera mic + face size), with a minimum shot length.
4. Switch angles on the timeline and by asking ("stay on the wide here", "cut to Stuart when he laughs").
5. Tests on synthetic offsets; then the owner's real multicam shoot.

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
