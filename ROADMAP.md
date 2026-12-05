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

### Stage 6 done: original graphics (redone — designed from scratch, no templates)
The first version used five fixed layouts with settings. The owner rejected that, rightly: the point was graphics
made from scratch for each request, able to copy any creator's style. Rebuilt:
- **A design agent per graphic.** Claude Code runs in the graphic's own folder with the HyperFrames skills
  (contract, motion, overlays, 450-block registry) and writes the graphic as an HTML/CSS/SVG/GSAP composition —
  anything a browser can draw: kinetic type hitting the spoken words, pop-ups, counters, charts, maps, arrows,
  full-frame cards, any creator's look.
- **It sees what it designs over.** The brief carries the exact words said underneath with their times, the house
  style, and stills plus the clip of the real footage. `review.sh` renders a draft and lays it over the footage at
  six moments; the agent looks at that contact sheet and fixes what's wrong (1–4 rounds).
- **Gates before it lands:** `hyperframes check` must pass (one automatic fix pass if not); the final render must be
  ProRes 4444 *with* transparency, the right length, and not empty.
- **Real layers.** The transparent render goes on its own video track above B-roll, so the preview and the export
  play exactly the same pixels; overlapping graphics get tracks of their own. The .otio carries them as clips on
  V3+ (transparent ProRes), so Resolve/Premiere get the real graphics.
- **Editable afterwards.** Ask ("make g1 bigger and red", "slower in", "say X instead", "make it 6 s") or type a
  change in the graphic panel; the agent changes the existing design rather than starting over. Every render is a
  git-tagged version in the graphic's folder; switch versions from the panel; ⌘Z works as everywhere else. The
  folder is a normal HyperFrames project, so it can also be opened and edited in the HyperFrames desktop app.
- **App:** Timeline ▸ New Graphic at Playhead… (⌘G) — describe it in your own words. The G lane shows each graphic
  with its live step (designing, reviewing it over the footage, rendering…), failures in red with Try Again.
  Designs left running when the app quit carry on when the project opens. Graphics pinned to the story move with
  the edit.
- **House style** (font, colours, style notes, logo) is set by asking and goes into every brief.
- Tested for real on the OS Pod footage: a MrBeast-style "100 PERCENT / THERE'S NO SHORTCUT" pop-up (words land on
  the spoken words; 2 min 42 s), two changes by asking (red + starburst; a polish pass so no word touches another
  on any frame), and a Nico-style typed-on episode title made from inside the app with ⌘G.
- Fixed on the way: review frames were grabbed inexactly (showed blank frames, hid word collisions) — now one exact
  pass, and the designer must check every entrance and exit frame by frame; the app saved to project.json even
  when another project file was opened — it now saves to the file it opened.
- Fixed on the way: the Ask model trusted chat history over the project ("it's already on") — the project state
  is now stated as the truth.
- 4 graphics tests (37 in total).

**Not done / gaps**
- Each graphic takes minutes (design agent + review renders + final render), not seconds.
- Uses the editor's Claude plan for the design agent: heavier usage per graphic than an Ask edit.
- Needs Node, ffmpeg, Chrome (HyperFrames downloads it) and internet (GSAP from a CDN, npx).
- Moving a graphic to a moment with different speech doesn't re-time it to the new words (ask for a change).
- "Copy this creator's style" works from the designer's own knowledge and the brief; analysing a real reference
  video and matching it is Stage 8.

## Stage 7 done: sound and captions
- **Music and sound effects** sit on a new A2 lane, pinned to a moment of the footage like B-roll, so they move with
  the edit. Add them from Timeline → Add Music / Add Sound Effect at Playhead (⇧⌘M / ⇧⌘K), or by asking
  ("put this song under the whole thing", "a ding when I say 100 percent"). Select one to set its level and how far
  it dips; drag to move; ⌫ removes.
- **Ducking:** music dips 14 dB whenever someone talks (from the transcript's word timings, gaps under 0.45 s
  closed), with a 0.15 s attack and 0.5 s release, plus a 1 s fade in and a 2 s fade out. Preview and export match.
- **Loudness:** exports are brought to −14 LUFS with peaks held at −1 dB (two-pass EBU R128). There's a toggle in
  the Export menu; Ask can set another level ("make it −16 for Spotify").
- **Captions:** every exported movie gets a matching .srt (≤32 characters per cue, broken at pauses and sentence
  ends). Timeline → Add Captions… (⇧⌘C) gets the designer to make **styled captions** for the whole edit, word by
  word, in any style you describe (MrBeast pop words, clean subtitles…). They're a graphic like any other, so you can
  change them by asking.
- **Graphics that go out of date:** if you re-cut under a graphic, it gets a yellow dot on the G lane and an
  "Update to the Edit" button that re-times it to the words now there.
- **Fix found by the new tests:** Whisper's word-end times often run past the cut that closes a shot. Captions,
  music length, B-roll and graphics over words all used to fall back to a guess there (captions came out 1.4 s long
  instead of the whole edit). They now end where the word's shot ends.
- **Tested on real footage** (the 97 s cams edit): song + ringtone effect + −14 LUFS → measured −13.7 LUFS
  integrated, −1.0 dB peak; 77-line SRT. 42 tests pass (5 new for sound and captions).

### Stage 7 gaps (honest)
- Styled (designed) captions use the same design agent as Stage 6 graphics, but I haven't run a full-length
  captions design yet: the first one will take several minutes and is the real test.
- Ducking is checked by unit tests on the volume curve, not by measuring the music level in the real export
  (the music and dialogue are mixed by then). Have a listen to s7.mov.
- I couldn't look at the new A2 lane in the running app (screen access wasn't approved while you were away);
  it builds and the logic is tested.
- Styled captions are a ProRes 4444 render the length of the edit: about 9 MB per second, so ~900 MB for this edit.
  Fine on the SSD, but long videos need a lighter format (Stage 8).
- No beat-matching of cuts to the music yet, and no sound-effect library: you bring the files.

### Stage 8 plan (next): copy a creator's style
1. Analyse a reference video (pacing, cut rhythm, caption and graphic style, music energy) and turn it into a style brief.
2. Apply that brief across pacing, graphics, captions and music.
3. Lighter graphics renders for long edits; cuts on the beat.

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
| Stage 6 (templates, rejected) | ~10 min | 8% (58→66%) | 1% (21→22%) |
| Stage 6 redo (from scratch) | ~25 min build + 3 real designs (~2.5 min each) | 28% (66→94%) | 4% (22→26%) |
| Stage 7 (sound and captions) | ~14 min | 9% (6→15%) | 1% (28→29%) |
