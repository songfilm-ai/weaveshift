# Broadcast Audio QA, Chapters, Snippets & Video Cues

Beyond rendering continuous mixes, WeaveShift provides automated post-render broadcast diagnostics, four chapter/tracklist sidecar formats, audition snippets, and a dedicated video cue-sheet generator (`weaveshift-cues`).

---

## 1. Streaming Broadcast Audio QA

Every `weaveshift-setlist` and `weaveshift-two-tracks` render automatically runs `weaveshift.broadcast_qa.run_broadcast_qa()` on the exported file and records the result under `broadcast_qa` in the JSON report.

### Measured Metrics

| Field | Standard / Method | Details |
| --- | --- | --- |
| `integrated_lufs` | ITU-R BS.1770-4 gated integrated loudness | Stateful two-stage biquad K-weighting (`+4.0 dB` high-shelf at `1681.97 Hz` + RLB high-pass at `38.14 Hz`), channel weights (`L/R/C = 1.0`, `LFE = 0.0`, `Ls/Rs = 1.41`), `400 ms` blocks with `100 ms` hop, `-70 LUFS` absolute gate and `-10 LU` relative gate. Returns `-70.0` for silent signals. |
| `true_peak_dbtp` | 4× oversampled True Peak (`dBTP`) | Hann-windowed 12-tap sinc interpolation across 3 fractional sample phases to catch inter-sample peaks that sample-peak meters miss. Returns `-120.0` for digital silence. |
| `splice_clicks` | Second-difference discontinuity scan | Inspects `±25 ms` windows around every transition boundary (fade start, A cut, overlap end, handoff takeover/fade-in, natural pause edges). Flags impulses where high-frequency spike `>= 0.02`, spike-to-median floor ratio `>= 8.0`, and post-spike `10 ms` tail RMS `< 0.35 × peak`, excluding spikes within `35 ms` of detected beats or drum onsets (`O(log N)` lookup). |

### Automatic Warnings & Failure Behavior

* **True Peak ceiling (`-0.5 dBTP`):** Emits a warning on `stderr` if `true_peak_dbtp > -0.5` (indicating inter-sample clipping risk for streaming encoders).
* **Splice clicks:** Emits a warning on `stderr` listing up to the first 8 detected timestamps (plus a `(+N more)` count if more are found).
* **Diagnostic-only guarantee:** Broadcast QA never fails or deletes a completed render. If an audio file cannot be inspected (for example, an environment without `ffmpeg` trying to inspect an MP3), WeaveShift logs a warning and omits `broadcast_qa`.
* **Bounded memory:** Reads WAV files directly in 10-second float64 chunks (~25–37 MiB peak RAM even on multi-hour 48 kHz sets). For compressed formats (such as MP3) that `libsndfile` cannot stream directly, WeaveShift decodes to a temporary unclipped 32-bit float (`pcm_f32le`) WAV via `ffmpeg` (`-protocol_whitelist file`) and streams that.

---

## 2. Chapter & Tracklist Export (`--export-chapters`)

Pass `--export-chapters` to `weaveshift-setlist` (or set `"export_chapters": true` with `--apply-manifest-settings`) to write four synchronized sidecar files next to your output mix:

```bash
weaveshift-setlist examples/setlist_example.json \
  -o output/my_set.wav \
  --apply-manifest-settings \
  --export-chapters
```

Chapter start times are derived monotonically from the rendered mix timeline (`0.0` for Track 1, `next_track_source_zero_in_mix_sec + source_b_cue_sec` for subsequent tracks) and written atomically alongside the audio output.

### Generated Sidecars

| Key in `chapter_files` | File Suffix | Format & Use Case |
| --- | --- | --- |
| `youtube` | `<base>.chapters.txt` | Paste-ready YouTube description chapters (`00:00 Track 1`, switching automatically to `H:MM:SS` when mix duration `>= 1 hour`). Warns on `stderr` if the setlist has fewer than 3 chapters or any chapter shorter than 10 seconds (YouTube's timeline-scrubbing rules). |
| `ffmetadata` | `<base>.ffmetadata` | FFmpeg `;FFMETADATA1` metadata file with millisecond `TIMEBASE=1/1000` `[CHAPTER]` blocks (escaping `\`, `=`, `;`, `#`). |
| `cue` | `<base>.cue` | Standard CD/DJ CUE sheet (`WAVE` or `MP3` file type, 75-fps `MM:SS:FF` `INDEX 01` stamps, plus `REM BPM` / `REM KEY` metadata when present). |
| `tracklist` | `<base>.tracklist.json` | Structured JSON (`title`, `source: "weaveshift"`, `tracks[]` with `start`, `end`, `title`, optional `artist`, `bpm`, `key`) directly ingestible by `mvdirector` Long-Form Mix Mode (`mvd analyze --mode mix`). |

All four formats strip non-printable control characters and embedded newlines before formatting.

### Embedding `.ffmetadata` Chapters with FFmpeg

To mux the exported chapters into an M4A, MP4, or MKV container without re-encoding your audio:

```bash
ffmpeg -i output/my_set.wav -i output/my_set.ffmetadata \
  -map_metadata 1 -map_chapters 1 -c copy output/my_set_chapters.mkv
```

---

## 3. Audition Snippets (`--make-snippets`)

Audition snippets let you review every transition quickly before listening to a full 60-minute render:

* **`weaveshift-setlist --make-snippets`:** Creates `<base>_transition_snippets/transition_<NN>_<from>_to_<to>.<ext>` (matching the output `.wav` or `.mp3` format), sliced from `max(0, mix_transition_start_sec - 12s)` to `min(mix_end, mix_transition_start_sec + 24s)`.
* **`weaveshift-two-tracks --make-snippets`:** Writes `<base>_<candidate>_snippet.<ext>` next to each rendered candidate, sliced from `max(0, a_fade_start_sec - 12s)` to `min(render_end, a_fade_start_sec + overlap_sec + 18s)`.

---

## 4. Video Cue Sheets (`weaveshift-cues`)

`weaveshift-cues` (`python -m weaveshift.cues`) analyzes source tracks to locate structural landmarks for music video editing or automated visualizers, and optionally maps those timestamps onto a rendered setlist timeline.

```bash
weaveshift-cues examples/setlist_example.json \
  --timeline output/weaveshift_demo.weaveshift_setlist_report.json \
  --out output/weaveshift_cues.csv
```

### Supported Inputs & Column Aliases

* **Track manifests (`manifest`):** Accepts WeaveShift JSON manifests (object with `"tracks"` or bare array) or CSV files. Accepted column/field aliases:
  * Audio path *(required)*: `path`, `file`, `filepath`, `audio_path`, `track_path`
  * Title: `title`, `track`, `name`, `track_title` (defaults to filename stem)
  * BPM hint: `bpm`, `tempo`
  * Key: `key`, `camelot_key`, `musical_key`
  * Visual mood: `visual_mood`, `mood`, `visual`, `prompt_mood`
* **Timelines (`--timeline`):** Accepts either a `.weaveshift_setlist_report.json` or a CSV file (matched by normalized track title — case-insensitive, parentheticals stripped). CSV timeline columns accept aliases such as `track_source_zero_in_mix_sec` / `start_sec` / `final_start_sec` and `transition_out_sec` / `mix_transition_start_sec` / `end_sec`.

### Cue Detection Heuristics

For each track (resampled to `22050 Hz` mono):

1. Computes smoothed RMS energy (`2.5s` window), onset strength (`2.0s` window), and spectral centroid (`3.0s` window), converts each to robust MAD z-scores, and forms a smoothed composite curve:
   ```text
   score = 0.55 * energy_z + 0.35 * onset_z + 0.10 * centroid_z
   ```
2. Detects tempo with `librosa.feature.tempo` (octave-folded to `[70, 160]` BPM or nearest octave of the manifest `bpm` hint).
3. Identifies four structural landmarks:
   * **`first_lift`:** First sustained (`>= 4s`) rise where energy stays above `baseline + 0.45 * (p72 - baseline)` across at least 75% of frames (searched between `min(8s, 5%)` and `55%` of track duration).
   * **`main_peak` & `second_peak`:** Top local maxima of `score` separated by at least `35s` within `[max(20s, 12%), 90%]` of track duration.
   * **`breakdown`:** Lowest-energy valley between `max(45s, 25%)` and `82%` of track duration (only computed for tracks `>= 90s`).
4. Assigns **`confidence`** from `main_peak`'s percentile in `score`: `high` (`> 92nd`), `medium` (`> 80th`), or `low`.

### Output CSV Columns (`CUE_FIELDNAMES`)

Each cue point exports four columns (`<cue>_source_sec`, `<cue>_source_timestamp`, `<cue>_final_sec`, `<cue>_final_timestamp`), where `final` timestamps are populated whenever `--timeline` maps `final_start_sec`:

```text
title, path, bpm_manifest, bpm_detected, key,
duration_sec, duration_timestamp,
final_start_sec, final_start_timestamp,
first_lift_source_sec, first_lift_source_timestamp, first_lift_final_sec, first_lift_final_timestamp,
main_peak_source_sec, main_peak_source_timestamp, main_peak_final_sec, main_peak_final_timestamp,
second_peak_source_sec, second_peak_source_timestamp, second_peak_final_sec, second_peak_final_timestamp,
breakdown_source_sec, breakdown_source_timestamp, breakdown_final_sec, breakdown_final_timestamp,
transition_out_sec, transition_out_timestamp,
visual_mood, confidence, notes
```

To prevent spreadsheet CSV formula injection, text cells starting with `=`, `+`, `-`, `@`, `\t`, or `\r` are automatically prefixed with `'`.
