# Bang On Editor — status and what's left

Bang On Entertainment's own AI video editor: a native Mac app. Feed it footage, tell it what you want in
plain English, get a clean edit back, then fine-tune it yourself on a real timeline.

Last updated: 5 December 2026.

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

## Stage 8 done: style, references and the "highly edited" pass
- **Match a Reference Video…** (Timeline menu, or `boe chat p.json x --reference video.mp4`): reads up to 6 min of
  any video and measures its cuts per minute, shot lengths, speaking pace, pauses (from the sound itself) and
  loudness. Claude then looks at its frames and describes the captions, graphics, colour, framing and music.
  The edit is matched to it: pauses cut to the same rhythm, punch-ins if it uses them, and every new graphic and
  caption gets the reference's real frames to copy. Tested on the 18-minute "iPhone 13 Review" in Downloads:
  read in 49 s, 6 cuts/min, 6.6 s shots, 192 words/min, 0.29 s pauses, −17 LUFS, minimal graphics, no captions.
- **Zooms**: hard punch-ins (MrBeast), smooth eased zooms, or slow push-ins, about every N seconds, placed on jump
  cuts and pauses (never mid-word), reset on camera changes, and **aimed at whoever is talking** (face tracker).
  A yellow bar on V1 shows where the picture is zoomed. Ask: "punch-ins every 3 seconds", "no zooms".
- **"Make it a highly edited YouTube video"** is one request: pacing, zooms, word-by-word captions, 4–8 graphics
  on the key lines, sound effects on the hits and music, in one go. Graphics are told what else is on screen so they
  don't collide, and captions keep the bottom third.
- **Three designers at once** (was one), and graphics are stored as HEVC with transparency: 19× smaller
  (27 MB → 1.4 MB for a 2.5 s pop-up), checked to keep their transparency or the ProRes is kept.
- **Acceptance test** (cams, 1 min 36 s): one plain-English request → 45 zooms (23 aimed at the speaker),
  captions for the whole edit, 8 original graphics ("ENTITLED" stamp, "100 PERCENT / THERE'S NO SHORTCUT",
  "LEAVE IT ALL ON THE PITCH" with a football, "WE'VE WON IT ALL" with confetti, a counting "20 ODD YEARS"…),
  9 sound effects (a whoosh picked by earshot from the whoosh pack in Downloads, z 4.96; pop and hit from
  earshot's bank), music ducked under speech. Export −13.9 LUFS, −1.0 dBTP; earshot: 89% of 131 cuts have a sound
  within 100 ms. Graphics took 10.5 min (3 at a time), captions ~10 min.
- **Bugs found by that test and fixed:**
  - An export whose range ran a hair past the end of the edit hung forever inside AVFoundation (the captions
    stuck at "Pulling the footage underneath"). Ranges are clamped now, every export goes through one queue, and a
    watchdog cancels and retries an export that stops moving.
  - A hang lost every finished graphic, because the CLI saved them only at the end. Each is saved as it lands, and
    a design that rendered but wasn't recorded is adopted on resume instead of redesigned (8 recovered in 0 s).
  - Captions jumped between centred and left-aligned. Designers are now told to keep one position and to check it.
  - The cut detector counted one cut twice on flashes. Cuts closer than 0.1 s are now merged.

### Stage 8 gaps (honest)
- Each graphic still takes 2–5 min and uses your Claude plan. HyperCut's template graphics change instantly.
- No colour grading yet (HyperCut has it), and no built-in effects library: you bring the files.
- Matching a creator's music is advice only (it says what the reference's music does; it doesn't pick a track).
- Zoom centres use the face tracker. On a one-camera clip the first zoom pass measures faces (seconds per minute
  of footage).
- OTIO doesn't carry the zooms yet, so Resolve gets the cut without them.

## Stage 9 done: real-world scale
- **Proxies**: footage bigger than HD gets a 540p copy made in the background (two at a time, hardware encoded),
  checked to be the same length, and used for playback only. Export always uses the originals. Real 4K test
  (pod-test, 16 min of 4096×2160): proxies in 163 s; scrubbing 99 ms → 23 ms a frame (4.3× faster).
  File → Play from Proxies switches it off.
- **Crash safety**: every save is atomic (a crash mid-save keeps the last good file), and a damaged project opens
  from its newest good version.
- **Project versions**: saved every couple of minutes and before every Ask edit, import and restore, newest 100
  kept. File → Project Versions… goes back to any of them (undoable).
- **Undo survives quitting** (last 50 steps, beside the project).
- **Clips are analysed in parallel**: sound measured 4 at a time, transcription 2 at a time, each clip joining the
  edit as it finishes.
- 52 engine tests (2 more run on real files when pointed at them).

### Stage 9 gaps (honest)
- Measured on one full camera of the real shoot (Pod Plus 2, 76.6 min, 4096×2160, 5.9 GB): analysed and
  transcribed in 3 min 46 s, peak memory 1.6 GB. Both cameras together haven't been timed in the app.
- Proxies for a full 76-minute camera weren't made in this test; from the 16-minute measurement expect ~13 min each.
- No owner sign-off yet on the acceptance video (Projects/cams/yt.mov).

## Stage 10 — finishing (done)
- **Plain subtitles by default**: white text with a soft shadow, fixed place, no animation; same font and position
  in the preview and the export (burned in by the compositor). Spelling fixes per word (`fix_word`). Designed
  captions only when asked.
- **Live graphics**: the preview plays each graphic from its own HyperFrames files in a web view, in step with the
  playhead. Text, colour, size and position changes show in about a second; the render happens at export.
  Words split into one span per letter are edited as one word; composition-variable text is changed too.
- **Colour**: looks (natural, warm, cool, cinematic, punchy, moody, B&W), exposure/contrast/saturation/warmth/tint/
  vignette, .cube LUTs, and a gentle camera match. Graded only on the story footage; graphics and subtitles keep
  their colours.
- **Sound effects library**: real recordings from Downloads/Music sorted into 13 kinds (180 found here); Ask places
  them by kind; the ones used are copied into the project's sfx folder so the project stands alone.
- **Premiere / Resolve export**: FCP7 XML (cut, zoom keyframes, B-roll, graphics, dialogue, sounds with levels), plus
  OTIO and an .srt.
- **Smooth motion**: the designer is told to use smooth eases (no back/elastic/bounce unless asked); a static check
  and a measured overshoot check on the render each get one fix pass. Reference videos are measured for how their
  text enters (dense frames) and the designer sees those strips.
- `boe still <project> <seconds> <out.png> [--look name]`: one preview frame built exactly as the app builds it.
- 64 engine tests.

### Stage 10 gaps (honest)
- Premiere import of the XML not tried in Premiere itself yet; zoom centre units unverified.
- Graphics sometimes have no exit animation; placement can still cover things (the TV logo in yt10).
- Camera match is a heuristic (average colour), not a real colour-chart match.
- A sound left in Downloads blocks the preview while macOS waits for the Downloads permission prompt
  (new picks are copied into the project; yt10's existing ones get copied once access is allowed).
- Subtitles use the transcript as heard ("you've to got work hard"); wrong words need `fix_word`.
- The Raphae/Raphael spelling is the owner's call.

### Biggest risks
1. "High-end" is taste, not a feature: it needs tuning on real footage over weeks, after the build.
2. Multicam sync fails in some conditions (no scratch audio, drift on long takes, loud rooms).
3. Graphics quality needs several rounds of feedback.
4. Everything so far ran on a 97-second clip; long shoots will surface speed and memory problems.

### Stage 11: ideas from Nick Saraev's "AI Video Editing" course (2026-12-06)
Checked the course against the app. Already here: retake and mistake cutting (FlubDetector), cut points at pauses,
the AI choosing graphics and transitions over A-roll, and recreating a reference style (StyleAnalyzer moves).
Added:
- **House graphics library.** The course's core idea is to build a motion-graphics library once and reuse it. Every
  finished graphic is now kept as editable source in `~/Library/Application Support/BangOnEditor/Graphics Library`
  (seeded with the 5 graphics from the app-made edit). A new design gets the closest ones as optional starting
  points. The designer still designs every graphic, and the brief and the reference style always come first (no fixed
  layouts, unlike the rejected first Stage 6). Delete the folder to turn it off.
- **Subtitles step aside under full-screen graphics.** Each render is measured; an opaque card hides or trims the
  cues under it, in the preview, the burn-in and the .srt. Older projects are measured when opened or exported.
- **Shotcraft motion cards** (Apache-2.0, 124 tuned recipes and a rulebook from real client rework), installed to
  `~/Library/Application Support/BangOnEditor/Shotcraft` by make-app.sh (source: SHOTCRAFT_SRC, default the copy in
  hypercut-studio/data/shotcraft; kept out of this repo). Each new graphic gets the 3 closest cards with their demos,
  the full card list and the rulebook. The designer ports the motion recipe to GSAP. House rules win (no bounce),
  and no Shotcraft branding.
- **The house library only takes graphics that made it into an export**, so redone or deleted ones never become
  starting points.
- **Graphics no longer collide or leave too soon.** The designer is told where the other graphics on screen at the
  same time sit (measured from their renders), and a graphic now runs 1.2 s past its last word, so the final beat
  holds about a second. Test: `Projects/beta-app/app3.mov`, "Teach vs build" at 33.4 s, designed in 160 s from
  Shotcraft cards. It clears the Kiran tag, and BUILD IT holds.
- **Export fix:** the last stretch of the edit now runs to the composition's true end. A 0.7 ms gap there made
  beta-app fail with -11841.

Not taken: the course's "generate dozens of style options and pick" loop (it costs a design per option, and usage
is tight) and cloud rendering.

### Stage 12: Premiere-style editing (2026-12-07)
- **Timeline like Premiere.** Selection tool (V) and razor (C); drag a clip on V1 to reorder it (an insert line shows
  where it lands); drag the edges of B-roll, sounds and graphics to trim them; snapping (S) to cuts, the playhead
  and other items. Add Edit ⌘K, ripple trims Q / W, In / Out (I, O, X), extract (; or '), copy and paste ⌘C / ⌘V,
  zoom to fit (`\`), J K L, Home / End, Esc clears the selection. All in the Edit menu too.
- **Effects panel** (side panel, "Effects" tab), searchable like Premiere's: Black & White, Old Film Flicker, Sepia,
  Gaussian Blur, Vignette, Warm, Cool, Punchy Contrast; transitions Cross Dissolve, Dip to Black, Dip to White,
  Whip Pan, Glitch. Double-click applies to the selected clip or cut; drag onto the timeline also works (not
  automation-tested). An "fx" badge marks clips with an effect.
- **Explainer cards with the speaker box** (Nick Saraev's style): a full-screen card with headline, subline and a
  data element, while the speaker shrinks into a rounded box on the right and comes back after. The AI picks these
  with `"layout":"card"`.
- **B-roll sorted on import.** Clips with no speech are marked B-roll, and each one gets a one-line description
  from three frames, so the AI knows what every shot shows when it places them.
- **Auto-Edit button**: one click for the full first edit (cuts, B-roll, graphics, subtitles, sound).
- Checked in the real app: effect applied by double-click, razor cut, drag-reorder of a clip, undo of all three.
  Card test: `Projects/beta-app/app4.mov` at 13–19 s (designed and rendered in about 3 min).

Honest gaps: no Effect Controls panel (scale, position, opacity keyframes per clip); a graphic can't be stretched
past the length it was rendered at (it re-designs instead); one B-roll track (V2) plus graphics, not V3+; the
in-app preview window capture sometimes shows a stale frame (exports are correct).

### Final test: asklibz edited by the software in the reference's style (2026-12-07)
New project `Projects/asklibz-final` from the raw video, 7 B-roll clips and 6 quiet sounds. Steps:
1. `boe chat --reference` studied the reference video.
2. House style and gentle zooms were set.
3. The Auto-Edit request ran with a style direction.

The AI then made four explainer cards, a name super, three B-roll flashes on "founder, operator, builder", a billboard
flash on "biggest brands", soft clicks and plain subtitles. Result: `final4.mov` (45 s).

What the test caught and fixed in the software:
- **A cut landed two words late.** The AI cut "as you know" and the editor removed "know, and I'm": cut points
  snapped to the nearest pause even past another word. They now stay between the two words (regression test).
- **Back-to-back cards made the speaker box grow and shrink between them.** Touching cards now share one box.
- **The CLI didn't describe B-roll** the way the app's import does, and took only one `--add-broll`. Both fixed.
- **Reference matching added 18 punch-ins** to a reference that uses none, because it read short shots (cuts to
  screens) as a reason to zoom. Fixed: it zooms only when the reference itself zooms; your zooms are kept otherwise.
- **Reference matching replaced the house style** with the reference's look. Fixed: the reference's look becomes
  the style only when there is none (or the old one came from an earlier reference). With a house style of your
  own, the designer is told your style wins and to take only restraint and pacing from the reference.

The source video already has a dark chart burned in at 13–19 s. The second card now covers it.

**Preview fix (found by the owner in the app):** the in-app preview never showed the speaker box, clip effects,
the colour grade or the whip/glitch/dip transitions; only exports did. AVPlayerItem copies its video composition,
and the copy turned the custom instruction subclass back into a plain one. `GradedInstruction` is now its own
instruction class, which AVFoundation passes through untouched (test: PlayerCopyTests). Exports render the same
pixels as before. Also fixed: the inspector's Length showed 0.0 s, and the toolbar's "Tool" label stacked vertically.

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
| Stages 8+9 (style, zooms, scale, acceptance edit) | ~4 h 27 min (06:12–10:39 UTC; most of it unattended renders) | crossed a window reset (19%→reset, then 0→29%) | 9% (30→39%) |
| Stage 10 (finishing) | ~1 h 15 min (10:45–12:00 UTC) | 56% (29→85%) | 8% (39→47%) |
| Stage 11 (course review, library, Shotcraft, subtitles, test graphic) | ~1 h 30 min | window reset midway, 8% after | 69→70% |
| Stage 12 (Premiere editing, effects, speaker-box cards, B-roll sort) | ~2 h | window reset midway, 23% after | 70→73% |

## Premiere gaps closed (2026-12-07)
- **Effect Controls** tab (Controls): Position, Scale, Rotation, Opacity for the selected clip or B-roll shot, with stopwatch keyframes, drag-or-type values, keyframe arrows and a keyframe strip. Renders in preview and export; goes to Premiere as Basic Motion / Opacity keyframes.
- **Video tracks V2–V5**: drag B-roll up and down; higher tracks draw on top; the Premiere XML keeps the tracks.
- **Graphics longer than their render**: they play in, freeze on the last fully-on moment, then play their exit (preview and export).
- **Separate sound recorder**: an audio-only file syncs to the cameras by sound, carries the sound, and never becomes the picture; stretches no camera filmed are black. An unsynced sound file stays out of the story.
- Whisper: any `ggml-*.bin` in the models folder is used (small.en was missing from this Mac).
- Not yet tested: dragging an effect from the Effects panel onto a clip.
