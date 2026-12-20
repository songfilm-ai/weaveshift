# Architecture, System Internals & Development

This document is written by engineers, for engineers. It explains how **WeaveShift** is architected, how audio flows through validation, DSP analysis, candidate scoring, rendering, Broadcast Audio QA, and sidecar export, what security boundaries the codebase enforces, and how to develop and extend the engine cleanly.

> For installation and Docker usage, see [Installation](installation.md) and [Docker Usage](docker.md). For embedding WeaveShift in another Python application (such as SongFilm's Audio Mix Studio) and inspecting report schemas, see [Using WeaveShift as a Library](library.md). For Broadcast QA, chapter export, and video cue sheets, see [Broadcast QA, Chapters & Video Cues](qa-and-chapters.md).

---

## 1. Layered System Architecture

Dependencies in `weaveshift/` point strictly downward. The foundation layer (`_version.py`, `_paths.py`, `profiles.py`, `audio.py`) owns path containment, atomic I/O, profile loading, format validation, and audio analysis primitives. Domain modules (`scoring.py`, `rendering.py`, `broadcast_qa.py`, `chapters.py`, `reports.py`) implement pure or file-level DSP, scoring, rendering, QA, and serialization logic. `plan.py` coordinates validation, analysis, candidate selection, override validation, and setlist timeline propagation without writing audio files. Finally, thin CLI entry points (`setlist.py`, `two_tracks.py`, `cues.py`) and shared CLI helpers (`_cli.py`) handle argument parsing, render orchestration, and exit-code mapping.

```mermaid
flowchart TB
    subgraph Entry["Entry Points & External Callers"]
        SetCLI["setlist.py\n(weaveshift-setlist)"]
        TwoCLI["two_tracks.py\n(weaveshift-two-tracks)"]
        CueCLI["cues.py\n(weaveshift-cues)"]
        Host["Host Services / Libraries\n(e.g. SongFilm Audio Mix Studio)"]
    end

    CLI["_cli.py (Shared planning flags, output resolution, atomic report writer, exit codes)"]

    subgraph Orchestration["Planning & Orchestration Layer"]
        Plan["plan.py\n(plan_two_track_mix, plan_setlist_mix,\noverride validation, timeline math)"]
    end

    subgraph Domain["DSP, Rendering, QA & Export Layer"]
        Score["scoring.py\n(candidate grid, TechnicalScoringConfig,\nprofile_candidate_score, choose_candidates)"]
        Render["rendering.py\n(TransitionAudio, build_transition_audio,\ncosine ducking, peak guard, export_audio)"]
        QA["broadcast_qa.py\n(streaming BS.1770-4 LUFS, 4x True Peak,\nsplice-click scan, FFmpeg float32 fallback)"]
        Chap["chapters.py\n(.chapters.txt, .ffmetadata, .cue,\n.tracklist.json)"]
        Rep["reports.py\n(report builders, schema validation,\nverdicts, analysis serialization)"]
    end

    subgraph Foundation["Foundation Layer"]
        Audio["audio.py\n(WAV/MP3 validation, parity checks,\nRMS/LUFS curves, tempo/key/vocals)"]
        Prof["profiles.py + configs/*.toml\n(ScoringProfile, 8 built-in profiles)"]
        Paths["_paths.py\n(atomic_write, resolve_contained, is_within)"]
        Ver["_version.py\n(APP_VERSION)"]
    end

    SetCLI & TwoCLI & CueCLI --> CLI
    SetCLI & TwoCLI & Host --> Plan & Render & QA & Rep
    SetCLI --> Chap
    CueCLI & Host --> Audio & Paths
    Plan --> Audio & Score & Prof & Rep
    Score --> Audio & Prof
    Render --> Audio & Paths
    QA --> Audio
    Chap --> Paths
    Rep --> Audio
    Audio --> Paths
    Prof --> Paths
    CLI --> Audio & Plan & Prof & Paths & Ver
```

---

## 2. Core Design Principles

1. **Strict Plan / Execute Separation (`plan.py` vs. `rendering.py` / CLIs):**
   All input validation, format parity checks, DSP analysis, candidate scoring, override bounds checking, and setlist timeline propagation run in `plan.py` and return immutable/structured plan objects (`TwoTrackMixPlan`, `SetlistMixPlan`) before any audio is stitched or exported. Downstream services (like SongFilm's Audio Mix Studio) can plan first, inspect or override choices, audition previews, and render later.
2. **Preserve Original Timing, Pitch, and Bit Depth:**
   WeaveShift never time-stretches, pitch-shifts, or silently resamples mismatched inputs. All tracks in a mix must share sample rate and channel count (plus WAV subtype for all-WAV chains). WAV exports force an explicit FFmpeg PCM/float codec matching the source subtype (`SUBTYPE_TO_WAV_CODEC`).
3. **In-Memory Scoring After Windowed Analysis:**
   During analysis, `audio.py` reads only the outgoing outro (`search_a_sec`) and incoming intro (`search_b_sec`) — automatically widened when profile limits require deeper coverage — and precomputes local stereo RMS and short-term LUFS curves in memory. Candidate search evaluates hundreds of `(a_cut, b_cue, overlap)` combinations without re-reading disk audio.
4. **Atomic Persistence & Bounded-Memory Verification:**
   Every file output (WAV/MP3 exports, JSON reports, cue CSVs, chapter sidecars, Demucs cache commits) writes to a sibling temp file and swaps atomically via `os.replace()` (`_paths.atomic_write`). Post-render Broadcast Audio QA streams in 10-second chunks so multi-hour 48 kHz renders verify in ~25–37 MiB peak RAM.

---

## 3. End-to-End Data & Control Flow

```mermaid
flowchart LR
    In["Inputs\nWAV/MP3 tracks +\noptional setlist JSON/txt"] --> Val["1. Validation & Parity\nRIFF/RF64 + soundfile / ffprobe\n+ pydub segment parity"]
    Val --> Win["2. Windowed DSP Analysis\nStereo RMS + short-term LUFS curves,\nbeats (octave-folded), onsets,\nK-S key/Camelot, vocals"]
    Win --> Grid["3. Candidate Search & Scoring\n22 A-cuts x 22 B-cues x overlaps\nTechnical score + TOML profile\n+ manifest overrides"]
    Grid --> PlanObj[("TwoTrackMixPlan /\nSetlistMixPlan")]
    PlanObj --> Stitch["4. Rendering & Stitching\nTransitionAudio(prefix, body)\nCosine soft-duck + safety pad\n+ 2s gain ramp + -1 dBFS guard"]
    Stitch --> Export["5. Atomic Export\nSingle .wav (matching codec)\nor .mp3 (320 kbps) + snippets"]
    Export --> BQA["6. Streaming Broadcast QA\nBS.1770-4 LUFS, 4x dBTP,\nsplice-click scan"]
    BQA --> Sidecars["7. Reports & Sidecars\n.weaveshift_*_report.json\n+ optional --export-chapters\n(.chapters.txt, .ffmetadata, .cue, .tracklist.json)"]
```

---

## 4. Subsystem Internals

### 4.1 Audio Format Validation & Parity (`audio.py`)

WeaveShift enforces strict format validation before expensive analysis or rendering:

* **Input validation (`validate_audio_input`)**: Accepts `.wav`, `.wave`, and `.mp3` files only (`is_file()` required).
  * **WAV:** Checks the 12-byte header for `RIFF` or `RF64` + `WAVE`, inspects metadata via `soundfile.info()`, enforces `format == "WAV"`, subtype in `{"PCM_16", "PCM_24", "PCM_32", "FLOAT", "DOUBLE"}`, and positive frames/duration/sample rate/channels.
  * **MP3:** Probes via `ffprobe` (`-protocol_whitelist file`, `--` path delimiter, 30s timeout) and requires a valid audio stream with positive duration, sample rate, and channel count. Emits a lossy-source note on `stderr`.
* **Pair and setlist parity (`validate_audio_pair_compatibility`, `plan.validate_setlist_formats`)**:
  * All tracks must match on `samplerate` and `channels`.
  * When **all** inputs are lossless WAV, `subtype` must also match (`compatibility_fields`). Mixed WAV+MP3 chains skip subtype comparison and export WAV using the first lossless WAV subtype found, or `PCM_16` if all inputs are MP3 (`resolve_wav_export_subtype`).
  * After decoding with `pydub.AudioSegment`, `validate_loaded_segment_parity` double-checks decoded `frame_rate` and `channels` so FFmpeg/pydub cannot silently reconcile mismatches.

### 4.2 Windowed DSP Analysis (`audio.py`)

For each transition junction, `plan._analyze_junction()` calls `analyze_audio()` on Track A's outro (`role="a"`) and Track B's intro (`role="b"`):

* **Auto-widened search windows (`plan._effective_search_windows`):**
  ```text
  effective_search_a_sec = max(search_a_sec, profile_trim_sec + max_overlap_sec)
  effective_search_b_sec = max(search_b_sec, profile_b_cue_sec + max_overlap_sec)
  ```
  This guarantees precomputed local RMS and LUFS curves always cover every candidate's fade/overlap window.
* **Windowed reads (`read_audio_window`):** WAV windows seek directly via `soundfile.read(start=..., frames=...)`; MP3 windows seek via `AudioSegment.from_file(..., start_second=..., duration=...)` and convert to stereo `float32` normalized to `[-1, 1]`.
* **Stereo-aware loudness & energy curves:**
  * `stereo_dbfs_from_samples`: Computes RMS across all samples and channels without summing L/R to mono (preventing phase-cancellation bias on wide stereo masters).
  * `compute_local_energy_curve`: Precomputes stereo RMS dBFS with `win_sec=0.25`, `hop_sec=0.10`.
  * `compute_local_lufs_curve`: Precomputes short-term `pyloudnorm` LUFS with `win_sec=3.0`, `hop_sec=0.25`.
  * Curves stay in memory on `AudioAnalysis` and are stripped by `reports.serialize_analysis()` (which records only `energy_curve_points` and `loudness_curve_points`).
* **Tempo, beats & octave folding (`fold_tempo`, `fold_tempo_to_hint`):**
  * Runs `librosa.beat.beat_track` at `22050 Hz` (up to 180s for Track B intro; reuses the already-loaded Track A window when spans match).
  * Without a manual BPM hint, `fold_tempo` folds tempos by whole octaves (up to 4 halvings/doublings) into `TEMPO_RANGE_BPM = (70.0, 160.0)` while thinning (`beats[::2]`) or midpoint-interpolating beat timestamps to stay grid-aligned.
  * With a manual BPM hint, `fold_tempo_to_hint` folds into `[2/3 * hint, 4/3 * hint]` — the exact 2:1 interval mapping every tempo to its nearest octave of the hint.
  * Onsets are extracted via `librosa.onset.onset_detect(..., backtrack=True)`.
* **Key & Camelot estimation (`estimate_key`, `parse_manual_key`, `camelot_compat`):**
  * Sanitizes non-finite samples, computes CQT chromagram (`chroma_cqt`), excludes silent frames (`frame_rms > peak_rms * 0.01`), rejects flat/atonal spectra below `MIN_CHROMA_CONTRAST = 0.12`, and correlates centered unit vectors against Krumhansl-Schmuckler major/minor profiles with a floor of `MIN_KEY_CORRELATION = 0.25` (returning `(None, None)` on noise/percussion).
  * `camelot_compat` scores exact match `1.0`, relative major/minor `0.88`, ±1 step same letter `0.82`, ±2 steps same letter `0.68`, other pairs `0.42`, and unknown keys `0.55`.
* **Vocal activity detection (`analyze_vocals`):**
  * `demucs`: Tries `demucs.api.Separator(model="htdemucs")` on MPS → CUDA → CPU (honoring `--no-mps`, retrying on CPU if GPU fails). If `demucs.api` is absent, falls back to `python -m demucs.separate --two-stems vocals` inside a temporary directory and atomically caches `vocals.wav` under `.weaveshift_demucs_cache/<sha256_key>/htdemucs/<stem>/vocals.wav`. Active frames use a `-60 dBFS` bleed floor (`MIN_VOCAL_PEAK_RMS = 1e-3`) and adaptive threshold `max(threshold_db, p72 - 10 dB)`.
  * `auto`: Tries `demucs`, falls back to `heuristic` on failure (default for `weaveshift-two-tracks`).
  * `heuristic`: Harmonic-percussive separation (`librosa.effects.hpss`) + midrange ratio (`250–3500 Hz` vs `80–8000 Hz`) + adaptive RMS threshold (`max(-36 dB, p70 - 8 dB)`), merged with `merge_gap=1.2s`, `min_len=0.4s` (default for `weaveshift-setlist`).
  * `none`: Returns no vocal segments and prints a warning to `stderr` that vocal-collision scoring is inert.

### 4.3 Candidate Search & Two-Tier Scoring (`scoring.py`, `profiles.py`)

1. **Search grid (`build_candidate_times`, `profile_search_parameters`):**
   * Collects A-cut candidates from Track A end, beats/onsets within `[duration - effective_trim, duration]`, and fixed trims `[0, 1, 2, 3, 4, 6, 8, 10, max_trim]`.
   * Collects B-cue candidates from `0.0` and Track B beats/onsets within `[0, min(effective_b_cue, duration - 1.0)]`.
   * Clusters times within `0.35s` and caps each axis to **22 points** (always preserving Track A's end and Track B's `0.0`).
   * Tests overlap lengths from `OVERLAP_LENGTHS = [2.0, 3.0, 4.0, 6.0, 8.0, 10.0, 12.0]`, filtered to `[preferred_overlap_min_sec, preferred_overlap_max_sec]` in `profile` mode (falling back to the full list with a warning if the range excludes all standard values).
2. **Tier 1 — Base technical score (`score_candidate`, `TechnicalScoringConfig`):**
   * `b_gain_db`: Blended `0.70 * (a_lufs - b_lufs) + 0.30 * (a_rms - b_rms)` (or RMS-only when LUFS is unavailable), clamped to `[-4.0, +4.0]` dB.
   * Weighted sum of six normalized `[0, 1]` components:
     * **Vocal safety (`0.34`)**: `1.0 - overlap_vocal_collision` (sampled at `0.1s` steps).
     * **Beat alignment (`0.17`)**: `clamp(1.0 - (b_beat_dist + a_cut_dist) / 1.0, 0, 1)`.
     * **Energy match (`0.15`)**: `0.65 * perceptual_lufs_score + 0.35 * rms_energy_score`.
     * **Placement (`0.12`)**: Tiered by Track A trim (`<=0.3s: 1.0`, `<=4s: 0.92`, `<=8s: 0.72`, else `0.45`), multiplied by `0.90` if `b_cue > 4s` or `0.78` if `b_cue > 8s`.
     * **Compatibility (`0.12`)**: `0.60 * tempo_score + 0.40 * camelot_compat`.
     * **Loudness (`0.10`)**: Tiered by `|b_gain_db|` (`<=2.0 dB: 1.0`, `<=3.2 dB: 0.75`, else `0.55`).
   * Plus **overlap bonuses** (`+0.08` when `|ΔBPM| > 12` and `overlap <= 4s`; `+0.06` when `compat > 0.82` and `overlap >= 6s`; `-0.06` when `overlap < 1s`) minus **vocal density penalty** (`0.20 * min(a_vocal_frac, b_vocal_frac)`).
3. **Tier 2 — Profile re-ranking (`profile_candidate_score`):**
   * Starts from `0.55 * base_score`, adds/subtracts overlap preference relative to `[preferred_overlap_min_sec, preferred_overlap_max_sec]` and `target_overlap_sec`, penalizes gain above `max_abs_b_gain_db`, tail trim above `max_tail_trim_sec`, cue depth above `max_b_cue_sec`, beat alignment below `min_beat_alignment`, adds weighted component bonuses, and subtracts `0.25 * vocal_collision * weight("vocal_collision")` (plus an extra `-0.18 * weight` penalty when `prefer_vocal_safety` is true, `vocal_collision > 0.05`, and `overlap >= 6s`).
   * The `smooth` candidate mode uses `profile_candidate_score` backed by the packaged `weaveshift/configs/smooth.toml` profile (`_smooth_profile()`).
4. **Named candidate selection & deduplication (`choose_candidates`):**
   * Selects up to 7 distinct candidates in order: `vocal_safe`, `beat_aligned`, `quick_cut`, `smooth`, `profile` (when a `ScoringProfile` is active), `vocal_ducked` (requires `0.05 < vocal_collision <= 0.42` and `beat_alignment >= 0.45`, computes Track A `soft_duck_db` in `[-3.0, -1.25]` dB), and `long_blend`.
   * `candidate_too_close()` rejects near-duplicates whose `a_fade_start_sec`, `b_cue_sec`, and `overlap_sec` all fall within `0.5s` of an already-chosen candidate.

### 4.4 Planning, Overrides & Timeline Propagation (`plan.py`)

* **`plan_two_track_mix`:** Validates params & audio pair, loads segments, analyzes A/B, generates/filters candidates by `--mode`, and builds ranked summaries.
* **`plan_setlist_mix`:** Requires `len(tracks) >= 2`. Validates all tracks up front (`validate_setlist_formats`), then plans each junction `i -> i+1` (`index = i + 1`):
  * Checks `manifest_settings["transition_overrides"]` (`index` match first, then exact `from`/`to` title match).
  * `natural` junctions skip DSP analysis entirely (`a_analysis = b_analysis = None`) and emit a `NaturalTransition(boundary_sec, pause_sec)`.
  * `manual` overrides (or any override containing `MANUAL_OVERRIDE_KEYS`) and `handoff` overrides start from the `recommended` base candidate (or named `mode`), validate finite bounds against track durations, and rescore via `score_candidate()` so component scores reflect the forced timing.
* **Setlist timeline propagation (`source_zero_in_mix_sec`):**
  Every track `i` has a projected source-zero offset `source_zero_in_mix_sec[i]` inside the assembled mix (`source_zero_in_mix_sec[0] = 0.0`):
  ```text
  mix_transition_start_sec = current_a_zero + selected.a_fade_start_sec
  b_start_in_mix_sec       = current_a_zero + candidate_b_start_offset_sec(selected) + pause_sec
  next_zero                = b_start_in_mix_sec - selected.b_cue_sec
  ```
  where `candidate_b_start_offset_sec` returns `boundary_sec` for `natural`, `a_cut_sec - takeover_overlap_sec` for `handoff`, and `a_fade_start_sec` for standard crossfades. Planning fails fast if `mix_transition_start_sec` falls outside the assembled mix or if `next_zero < 0`.

### 4.5 Audio Rendering, Soft Ducking & Peak Protection (`rendering.py`)

Both two-track export and setlist stitching share `build_transition_audio(seg_a, seg_b, cand) -> TransitionAudio(prefix, body)`:

* **Two-track mode (`render_candidate`):** Exports `apply_final_peak_guard(transition.full)` (and optional snippet from `a_fade_start_ms - 12s` to `a_fade_start_ms + overlap_ms + 18s`).
* **Setlist mode (`setlist.build_continuous_mix`):** Initializes `final = segments[0]` and for each junction replaces the tail cleanly with:
  ```python
  tail = build_transition_audio(segments[i], segments[i + 1], selected).body
  final = final[:mix_transition_start_ms] + tail
  ```
  After all junctions are chained, applies a single whole-mix `-1.0 dBFS` peak guard so no splice discontinuity is introduced between tracks.
* **DSP safety details inside `build_transition_audio`:**
  * Clamps `fade_out` and `fade_in` lengths to actual slice durations (avoiding a pydub length-doubling bug when fade duration exceeds slice length).
  * Handles 24-bit audio (`sample_width == 3`) inside NumPy `_apply_envelope()` by upcasting to 32-bit for math and restoring 24-bit width afterward.
  * `apply_soft_duck()` uses C¹-smooth raised-cosine attack (`250 ms`) and release (`700 ms`) ramps, scaled proportionally on short segments.
  * Computes `predicted_overlap_peak = conservative_sum_peak_db(raw_a_tail.max_dBFS, raw_b_head.max_dBFS)` and applies `transition_safety_pad_db = clamp(-1.0 - predicted_overlap_peak, -6.0, 0.0)` to both tracks during the overlap, followed by a sample-smooth linear gain ramp (`apply_gain_ramp`) back to `0.0 dB` over up to `2000 ms` of Track B continuation.
  * Exports atomically via `export_audio()` using `SUBTYPE_TO_WAV_CODEC` for WAV or `320k` bitrate for MP3.

### 4.6 Streaming Broadcast Audio QA (`broadcast_qa.py`)

Runs automatically after `weaveshift-setlist` and `weaveshift-two-tracks` renders via `run_broadcast_qa()` (diagnostic-only: logs warnings and returns `None` on error rather than failing a completed render):

* **Bounded-memory streaming (`_analyze_broadcast_soundfile`):** Reads `10s` float64 chunks (`chunk_seconds=10.0`) directly from `soundfile.SoundFile`. For compressed inputs (e.g. MP3) that libsndfile cannot open, `analyze_broadcast_audio` decodes to a temporary unclipped `pcm_f32le` WAV via FFmpeg (`-protocol_whitelist file`, 300s timeout).
* **ITU-R BS.1770-4 Integrated LUFS:** Stateful two-stage biquad K-weighting (`lfilter(..., zi=...)`: Stage 1 high-shelf `+4.0 dB` at `1681.97 Hz`, Stage 2 RLB high-pass at `38.14 Hz`; skipped if `sr <= 3400`), channel weights (`L/R/C=1.0`, `LFE=0.0`, `Ls/Rs=1.41`), `400 ms` blocks with `100 ms` hop, `-70 LUFS` absolute gate and `-10 LU` relative gate.
* **4× Oversampled True Peak (`dBTP`):** Hann-windowed 12-tap sinc interpolation kernels across 3 fractional phases with a 12-sample carry buffer (`_TRUE_PEAK_OVERLAP`) across chunk boundaries. Warns when `true_peak_dbtp > -0.5 dBTP` (`TRUE_PEAK_WARN_DBTP`).
* **Transition splice-click diagnostics (`scan_splice_clicks`, `transition_qa_targets`):** Computes second-difference high-frequency discontinuity (`|diff(mono, n=2)|`) inside ±25 ms windows around transition boundaries (50 ms chunk carry). Flags impulses where `peak >= 0.02`, `peak / median_10ms_floor >= 8.0`, and `tail_rms < 0.35 * peak` (excluding sustained musical attacks), skipping spikes within `35 ms` of known beats/onsets via `O(log N)` `bisect_left`.

### 4.7 Chapters & Video Cue Sheets (`chapters.py`, `cues.py`)

* **`chapters.py` (`--export-chapters`):** Derives monotonic, gap-free `MixChapter` spans from the setlist timeline (`next_track_source_zero_in_mix_sec + source_b_cue_sec`) and atomically writes four sidecars: YouTube `.chapters.txt` (enforcing `00:00` start, `H:MM:SS` when duration `>= 3600s`, and `<3` chapter / `<10s` warnings), FFmpeg `;FFMETADATA1` `.ffmetadata`, 75-fps CD-frame `.cue`, and `mvdirector`-compatible `.tracklist.json`.
* **`cues.py` (`weaveshift-cues`):** Resamples each full track to `22050 Hz` mono and computes a smoothed composite curve (`0.55 * energy_z + 0.35 * onset_z + 0.10 * centroid_z` using robust MAD z-scores) to locate `first_lift`, `main_peak`, `second_peak`, and `breakdown`, plus octave-folded `librosa.feature.tempo` BPM detection. Maps source cues onto final mix time when `--timeline` is given, neutralizes CSV spreadsheet formula prefixes, and writes atomically.

---

## 5. Source Code Map

```text
weaveshift/
  __init__.py         package docstring
  _version.py         single source of truth for APP_VERSION (read dynamically by pyproject.toml)
  _paths.py           atomic_write, atomic_copy, atomic_write_text, expand_user, is_within, resolve_contained
  _cli.py             shared CLI planning flags, resolve_output, atomic write_report, warn_unused_profile, run_cli
  audio.py            WAV/MP3 validation, parity checks, AudioAnalysis/TransitionCandidate/NaturalTransition,
                      RMS/LUFS curves, tempo octave folding, K-S key/Camelot, Demucs/heuristic vocal analysis
  profiles.py         ScoringProfile dataclass, BUILTIN_PROFILES, regex-validated built-in & custom TOML loader
  scoring.py          TechnicalScoringConfig, candidate grid, score_candidate, profile_candidate_score, choose_candidates
  rendering.py        TransitionAudio, build_transition_audio, raised-cosine soft duck, gain ramp, peak guard, export_audio
  plan.py             TrackSpec, TwoTrackMixPlan, SetlistMixPlan, JunctionPlan, override validation, timeline math
  reports.py          REPORT_SCHEMA_VERSION, build_two_track_report, build_setlist_report, validate_report_schema
  broadcast_qa.py     BroadcastAudioReport, streaming BS.1770-4 LUFS, 4x True Peak, splice-click scan, FFmpeg fallback
  chapters.py         MixChapter, chapters_from_setlist_report, YouTube / FFmetadata / CUE / tracklist JSON exporters
  cues.py             weaveshift-cues CLI: CSV/JSON manifest & timeline readers, energy/peak/breakdown cue detector, CSV writer
  setlist.py          weaveshift-setlist CLI: manifest loader, allowlisted settings merge, tail stitching, snippets, chapters, QA
  two_tracks.py       weaveshift-two-tracks CLI: multi-candidate rendering, snippets, Broadcast QA, ranked mix report
  configs/*.toml      8 packaged built-in TOML profiles (edm, smooth, vocal_trance, vocal_trance_strict, lounge, jazz, heart, cinematic)
```

---

## 6. Security Architecture & Threat Mitigations

WeaveShift processes untrusted manifests and audio files locally. The table below maps each threat vector to its mitigation in code:

| Threat Vector | Mitigation | Code Location |
| --- | --- | --- |
| **Manifest path traversal & symlink escape** | Track paths in JSON/text setlists and cue manifests resolve via `resolve_contained()` / `resolve_audio_path()` and must stay within the manifest directory (or `--audio-root` for cues). Symlinks are resolved before containment checks; `..`, outside absolute paths, and `~` escapes are rejected unless CLI-only `--allow-outside-manifest-dir` is passed. Empty/dot-only paths and directories are rejected. | [`_paths.py`](../weaveshift/_paths.py), [`setlist.py`](../weaveshift/setlist.py), [`cues.py`](../weaveshift/cues.py), [`audio.py`](../weaveshift/audio.py) |
| **Arbitrary config / output redirection via manifest** | `--apply-manifest-settings` uses a strict typed allowlist (`APPLIABLE_MANIFEST_SETTINGS`). CLI-only path flags (`output`, `scoring_config`, `allow_outside_manifest_dir`) cannot be set from a manifest; unknown keys emit a warning and are ignored. | [`setlist.py`](../weaveshift/setlist.py) |
| **Profile & Demucs model path traversal** | Built-in profile names must match `^[A-Za-z0-9_-]+$`; Demucs model names must match `^[A-Za-z0-9][A-Za-z0-9_.-]*$`. Demucs CLI runs in a temp staging dir and verifies cached `vocals.wav` stays strictly inside `.weaveshift_demucs_cache/<key>`. | [`profiles.py`](../weaveshift/profiles.py), [`audio.py`](../weaveshift/audio.py) |
| **FFmpeg / FFprobe protocol & flag injection** | All `ffprobe`, `ffmpeg`, and `demucs.separate` subprocess calls use explicit `list[str]` argv (`shell=False`), resolve audio inputs to absolute paths, pass `--` before paths where supported, enforce `-protocol_whitelist file` (blocking SSRF/network URLs inside media/playlists), and set subprocess timeouts (`30s` / `300s`). | [`audio.py`](../weaveshift/audio.py), [`broadcast_qa.py`](../weaveshift/broadcast_qa.py) |
| **Spreadsheet CSV formula injection** | `weaveshift-cues` prefixes any cell starting with `=`, `+`, `-`, `@`, `\t`, or `\r` with `'` (`_csv_safe`). | [`cues.py`](../weaveshift/cues.py) |
| **Chapter / metadata injection** | `chapters.py` strips non-printable control characters and newlines (`_clean_line`), escapes `\`, `=`, `;`, `#` in `;FFMETADATA1`, replaces `"` with `'` in CUE strings, and serializes JSON with `allow_nan=False`. | [`chapters.py`](../weaveshift/chapters.py), [`_cli.py`](../weaveshift/_cli.py) |
| **NaN / Inf / out-of-range numeric payloads** | Planning parameters, manifest settings, BPMs, override fields, and TOML profile numbers reject booleans, `NaN`, `Inf`, negative cues (which pydub would interpret from track end), and out-of-bounds values. Reports enforce strict RFC 8259 JSON (`allow_nan=False`). | [`plan.py`](../weaveshift/plan.py), [`profiles.py`](../weaveshift/profiles.py), [`setlist.py`](../weaveshift/setlist.py), [`_cli.py`](../weaveshift/_cli.py) |
| **Partial / corrupted files on crash** | All exports, reports, CSVs, chapter sidecars, and Demucs cache commits write to sibling temp files (preserving readable permissions / `0o644`) and atomically swap via `os.replace()`. | [`_paths.py`](../weaveshift/_paths.py), [`rendering.py`](../weaveshift/rendering.py) |

---

## 7. Development, Testing & Quality Gates

### Local Verification Commands

```bash
python -m pip install -e ".[dev]"
python -m pytest      # runs with --cov=weaveshift --cov-fail-under=70
basedpyright          # basic mode, Python 3.11 target, checks weaveshift/
```

CI ([`.github/workflows/tests.yml`](../.github/workflows/tests.yml)) runs `basedpyright` on Python 3.12 and `python -m pytest` across Python 3.11 and 3.12 with `ffmpeg` installed.

### Cloudless Test Suite Architecture

All tests run offline with zero copyrighted audio, zero GPU, and zero Demucs model weights. Procedural audio generators in [`tests/audio_helpers.py`](../tests/audio_helpers.py) synthesize deterministic multi-rate/multi-subtype WAVs and MP3s on demand inside pytest `tmp_path` directories.

| Test Module | Coverage Area |
| --- | --- |
| `test_wav_validation.py`, `test_mp3_support.py`, `test_audio_fixtures.py` | RIFF/RF64 validation, subtype/sample-rate parity, mixed WAV/MP3 chains, MP3 export |
| `test_two_tracks_core.py`, `test_smooth_mode.py`, `test_profiles.py` | Candidate grid, base & profile scoring, `smooth.toml` behavior, TOML validation |
| `test_setlist.py`, `test_setlist_build.py` | Manifest loading, `--apply-manifest-settings`, overrides (`manual`, `handoff`, `natural`), timeline propagation, snippets |
| `test_audio_enhancements_and_chapters.py` | Tempo octave folding, key/vocal hardening, raised-cosine ducking, atomic I/O, chapter sidecars |
| `test_broadcast_qa.py` | Streaming BS.1770-4 LUFS, 4x True Peak, splice-click detection, beat/onset exclusion, FFmpeg fallback |
| `test_cues.py`, `test_cue_golden.py` | `weaveshift-cues` CSV/JSON manifests, timeline mapping, peak/breakdown cues, formula neutralization |
| `test_cli.py`, `test_examples.py` | Shared CLI helpers, exit codes, end-to-end shipped example smoke tests |
| `test_hardening.py`, `test_qa_and_security_audit.py`, `test_refactor_quality.py`, `test_review_fixes.py` | Path traversal, symlink escape, allowlists, NaN/Inf rejection, DSP edge cases, security regressions |

---

## 8. Developer Recipes

### Adding a New Built-In Scoring Profile
1. Add `weaveshift/configs/<name>.toml` with `name`, `description`, `[weights]`, `[preferences]`, and `[limits]` (matching the schema in [Scoring Profiles](profiles.md)).
2. Add `<name>` to `BUILTIN_PROFILES` in [`weaveshift/profiles.py`](../weaveshift/profiles.py).
3. Add a test in `tests/test_profiles.py` verifying loading, bounds, and candidate selection.
4. Document the profile in [docs/profiles.md](profiles.md) and [README.md](../README.md).

### Adding a New Candidate or Transition Mode
1. For a scored candidate mode: add candidate pool selection in `choose_candidates()` ([`scoring.py`](../weaveshift/scoring.py)) and register its name in `CANDIDATE_MODES` ([`_cli.py`](../weaveshift/_cli.py)) so both CLIs and `TRANSITION_MODES` pick it up automatically.
2. For a structural/semantic transition (like `natural` or `handoff`): update `SetlistTransition` / `TransitionCandidate` in [`audio.py`](../weaveshift/audio.py), planning & `candidate_b_start_offset_sec` in [`plan.py`](../weaveshift/plan.py), audio rendering in `build_transition_audio()` ([`rendering.py`](../weaveshift/rendering.py)), QA boundary targets in `transition_qa_targets()` ([`broadcast_qa.py`](../weaveshift/broadcast_qa.py)), and report fields in [`setlist.py`](../weaveshift/setlist.py) / [`reports.py`](../weaveshift/reports.py).
3. Add unit and end-to-end tests plus doc updates in [docs/overrides.md](overrides.md) and [docs/manifests-and-audio.md](manifests-and-audio.md).

### Adding a New Chapter Export Format
1. Implement a pure formatter function in [`weaveshift/chapters.py`](../weaveshift/chapters.py) using `_clean_line()` and format-appropriate escaping.
2. Add the suffix key to `CHAPTER_FILE_SUFFIXES` and wire it into `export_chapters()`.
3. Add unit + injection-escaping tests in `tests/test_audio_enhancements_and_chapters.py` and document it in [docs/qa-and-chapters.md](qa-and-chapters.md).

---

## 9. Known Limitations & Engineering Subtleties

* **Discrete overlap grid (`OVERLAP_LENGTHS` cap at `12.0s`):** Candidate search evaluates `[2.0, 3.0, 4.0, 6.0, 8.0, 10.0, 12.0]` seconds. Built-in profiles whose `preferred_overlap_max_sec` exceeds `12.0` (`lounge`: `15.0`, `jazz`: `14.0`, `heart`/`cinematic`: `18.0`) still search up to `12.0s` unless `OVERLAP_LENGTHS` is expanded or a `manual` override specifies a longer overlap.
* **No time-stretching or stem-file mixing:** Full-mix sources keep original tempo and pitch; multi-stem input mixing is intentionally out of scope in `1.x`.
* **MP3 encoder delay:** Lossy MP3 inputs may introduce small encoder padding or re-encoding artifacts at transition boundaries; WAV masters remain recommended for release renders.
* **Heuristic vs. Demucs vocal accuracy:** `--vocal-method heuristic` estimates harmonic midrange presence rather than true vocal separation, so busy synth/guitar leads can register as vocal activity. Use `--vocal-method demucs` when accurate vocal boundaries matter, and clean up `.weaveshift_demucs_cache/` periodically after large QA batches.
* **Report `artist` field:** `chapters_from_setlist_report()` supports an optional `artist` field on track dicts when invoked programmatically, while `TrackSpec` in `setlist.py` currently persists `path`, `title`, `bpm`, and `key`.
