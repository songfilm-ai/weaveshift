# Using WeaveShift as a Python Library

All three WeaveShift CLIs (`weaveshift-setlist`, `weaveshift-two-tracks`, `weaveshift-cues`) are thin wrappers over Python modules designed to be embedded directly in host applications, web services, or batch pipelines (for example, SongFilm's Audio Mix Studio calls `weaveshift.audio`, `weaveshift.plan`, `weaveshift.rendering`, `weaveshift.profiles`, and `weaveshift.cues` directly).

---

## 1. Quick Examples

### Plan and Render a Two-Track Transition

```python
from pathlib import Path
from weaveshift.audio import resolve_wav_export_subtype
from weaveshift.broadcast_qa import run_broadcast_qa, transition_qa_targets
from weaveshift.plan import candidate_b_start_offset_sec, plan_two_track_mix
from weaveshift.rendering import render_candidate

mix_plan = plan_two_track_mix(
    "track_a.wav",
    "track_b.wav",
    mode="profile",
    profile="vocal_trance",
    vocal_method="heuristic",
)

cand = mix_plan.candidates[0]
out_path = Path("output/transition_profile.wav")
subtype = resolve_wav_export_subtype([mix_plan.track_a_wav_info, mix_plan.track_b_wav_info])

render_candidate(
    mix_plan.seg_a,
    mix_plan.seg_b,
    cand,
    out_path,
    snippet_path=Path("output/transition_profile_snippet.wav"),
    output_subtype=subtype,
)

# Optional post-render Broadcast Audio QA
b_zero = candidate_b_start_offset_sec(cand) - cand.b_cue_sec
bounds, onsets = transition_qa_targets(
    cand,
    a_zero_sec=0.0,
    b_zero_sec=b_zero,
    track_a_analysis=mix_plan.track_a_analysis,
    track_b_analysis=mix_plan.track_b_analysis,
)
qa = run_broadcast_qa(out_path, boundary_times=bounds, drum_onset_times=onsets)
```

### Plan, Stitch, and Export Chapters for a Multi-Track Setlist

```python
from dataclasses import asdict
from pathlib import Path
from weaveshift.audio import resolve_wav_export_subtype, sec_to_ms
from weaveshift.chapters import chapters_from_setlist_report, export_chapters
from weaveshift.plan import TrackSpec, plan_setlist_mix
from weaveshift.rendering import apply_final_peak_guard, build_transition_audio, export_audio

tracks = [
    TrackSpec(path="masters/01.wav", title="Opening", bpm=124.0, key="A minor"),
    TrackSpec(path="masters/02.wav", title="Peak", bpm=126.0, key="E minor"),
    TrackSpec(path="masters/03.wav", title="Outro", bpm=126.0, key="G major"),
]

plan = plan_setlist_mix(
    tracks,
    transition_mode="profile",
    profile="edm",
    vocal_method="heuristic",
)

# Stitch tails using the same transition renderer as the CLI
final = plan.segments[0]
for junction in plan.junctions:
    i = junction.index - 1
    tail = build_transition_audio(plan.segments[i], plan.segments[i + 1], junction.selected).body
    final = final[: sec_to_ms(junction.mix_transition_start_sec)] + tail

final = apply_final_peak_guard(final, target_dbfs=-1.0)
out_path = Path("output/setlist.wav")
subtype = resolve_wav_export_subtype(plan.wav_infos)
export_audio(final, out_path, subtype)

# Derive and write chapter sidecars (.chapters.txt, .ffmetadata, .cue, .tracklist.json)
report_stub = {
    "tracks": [asdict(t) for t in plan.tracks],
    "track_source_zero_in_mix_sec": plan.source_zero_in_mix_sec,
    "transitions": [
        {
            "mix_transition_start_sec": j.mix_transition_start_sec,
            "next_track_source_zero_in_mix_sec": j.next_track_source_zero_in_mix_sec,
            "source_b_cue_sec": j.selected.b_cue_sec,
        }
        for j in plan.junctions
    ],
    "output_duration_sec": len(final) / 1000.0,
}
chapters = chapters_from_setlist_report(report_stub)
written_files, yt_warnings = export_chapters(
    chapters,
    out_path.with_suffix(""),
    out_path.name,
    len(final) / 1000.0,
    title="My Set",
)
```

### Generate Video Cue Points Programmatically

```python
from pathlib import Path
from weaveshift.cues import CueResult, add_final_time, analyze_track, write_results

audio_file = Path("masters/01.wav")
duration_sec, bpm_detected, cues, confidence, notes = analyze_track(audio_file, bpm_hint=124.0)

row = CueResult(
    title="Opening",
    path=str(audio_file),
    bpm_manifest=124.0,
    bpm_detected=bpm_detected,
    key="A minor",
    duration_sec=duration_sec,
    final_start_sec=0.0,
    transition_out_sec=210.0,
    first_lift_sec=cues["first_lift"],
    main_peak_sec=cues["main_peak"],
    second_peak_sec=cues["second_peak"],
    breakdown_sec=cues["breakdown"],
    visual_mood="neon skyline",
    confidence=confidence,
    notes=notes,
)
write_results(Path("output/cues.csv"), [row])
```

---

## 2. Public vs. Internal Module Surface

Modules prefixed with `_` (`_cli`, `_paths`, `_version`) are internal implementation details and may change between minor releases. Host applications should import from the domain modules below:

| Module | Key Public Types & Functions | Purpose |
| --- | --- | --- |
| `weaveshift.audio` | `validate_audio_input`, `audio_info`, `compatibility_fields`, `validate_audio_pair_compatibility`, `load_audio_segment`, `validate_loaded_segment_parity`, `resolve_wav_export_subtype`, `analyze_audio`, `fold_tempo`, `fold_tempo_to_hint`, `estimate_key`, `parse_manual_key`, `camelot_compat`, `sec_to_ms`, `format_timestamp`, `AudioAnalysis`, `VocalSegment`, `TransitionCandidate`, `NaturalTransition`, `SetlistTransition` | Input validation, format parity, windowed DSP analysis, and core transition data types. |
| `weaveshift.profiles` | `BUILTIN_PROFILES`, `ScoringProfile`, `builtin_profile_path`, `load_scoring_profile` | Built-in profile discovery and TOML profile loading/validation. |
| `weaveshift.scoring` | `TechnicalScoringConfig`, `DEFAULT_TECHNICAL_SCORING`, `score_candidate`, `profile_candidate_score`, `smooth_candidate_score`, `profile_search_parameters`, `choose_candidates` | Candidate grid generation, Tier-1 technical scoring, Tier-2 profile re-ranking, and deduplicated candidate selection. |
| `weaveshift.plan` | `TrackSpec`, `TwoTrackMixPlan`, `SetlistMixPlan`, `JunctionPlan`, `plan_two_track_mix`, `plan_setlist_mix`, `validate_setlist_formats`, `select_candidate`, `filter_candidates_by_mode`, `candidate_b_start_offset_sec`, `build_natural_transition`, `apply_manual_transition_override`, `apply_handoff_transition_override` | Plan/execute boundary: analyzes tracks, validates overrides, and computes mix timelines without writing output audio. |
| `weaveshift.rendering` | `TransitionAudio`, `build_transition_audio`, `render_candidate`, `apply_soft_duck`, `apply_gain_ramp`, `apply_final_peak_guard`, `export_audio`, `export_wav_matching_subtype`, `export_mp3`, `snippet_window_ms` | Pure transition rendering, raised-cosine soft ducking, overlap safety padding, peak guard, and atomic WAV/MP3 export. |
| `weaveshift.broadcast_qa` | `BroadcastAudioReport`, `TRUE_PEAK_WARN_DBTP`, `analyze_broadcast_audio`, `run_broadcast_qa`, `transition_qa_targets`, `format_broadcast_qa_warnings`, `integrated_lufs`, `true_peak_dbtp`, `scan_splice_clicks` | Bounded-memory post-render ITU-R BS.1770-4 LUFS, 4× True Peak, and transition splice-click diagnostics. |
| `weaveshift.chapters` | `MixChapter`, `CHAPTER_FILE_SUFFIXES`, `chapters_from_setlist_report`, `format_youtube_chapters`, `format_ffmetadata_chapters`, `format_cue_sheet`, `build_tracklist_document`, `export_chapters` | Chapter timeline extraction and YouTube, FFmpeg, CUE, and `mvdirector` tracklist JSON export. |
| `weaveshift.cues` | `Track`, `TimelineRow`, `CueResult`, `CUE_FIELDNAMES`, `read_tracks`, `read_timeline`, `analyze_track`, `add_final_time`, `write_results` | Structural cue-point extraction (`first_lift`, `main_peak`, `second_peak`, `breakdown`) and CSV export. |
| `weaveshift.reports` | `REPORT_SCHEMA_VERSION`, `build_two_track_report`, `build_setlist_report`, `validate_report_schema`, `ranked_candidate_summary`, `candidate_verdict`, `serialize_analysis` | JSON report construction, schema validation, and human-readable verdicts. |

---

## 3. Ecosystem Integration Notes

WeaveShift is designed to interoperate cleanly with sibling SongFilm ecosystem tools:

* **SongFilm Audio Mix Studio (`songfilm_api.mix_service` & `mix_profiles`):**
  * Validates uploaded tracks with `audio.validate_audio_input()`, `audio.audio_info()`, and `audio.compatibility_fields()`.
  * Loads packaged profiles via `profiles.BUILTIN_PROFILES` and `profiles.builtin_profile_path()`.
  * Splits long-running work into async **plan** jobs (`plan.plan_two_track_mix()` / `plan.plan_setlist_mix()`), **preview** renders (`rendering.render_candidate()`), and **execute** renders (`rendering.build_transition_audio()` + `apply_final_peak_guard()` + `export_audio()`).
  * Generates video cue sheets via `cues.analyze_track()` and `cues.write_results()`, then bridges the finished mix and tracklist directly into a SongFilm Long-Form Mix video project.
* **`mvdirector` Long-Form Mix Mode (`mvd analyze --mode mix`):**
  * Consumes WeaveShift's `<base>.tracklist.json` (or `<base>.cue`) exported via `--export-chapters` as `inputs/tracklist.json`, preserving track titles, exact `start`/`end` boundaries, BPM, and musical key per chapter.

---

## 4. JSON Report & Sidecar Schemas

All JSON files written by WeaveShift are serialized as strict RFC 8259 JSON (`allow_nan=False`) and validated by `reports.validate_report_schema()`. Current `schema_version` is `"1.0.0"`.

### 4.1 Setlist Report (`<base>.weaveshift_setlist_report.json`)

```json
{
  "app": "WeaveShift 1.1.0 Setlist Builder",
  "schema_version": "1.0.0",
  "input_policy": "WAV and MP3 full-mix inputs. Output is a single .wav or .mp3 file. Stem analysis/rendering deferred.",
  "transition_mode": "profile",
  "transition_overrides": [],
  "profile": "edm",
  "scoring_config": null,
  "vocal_method": "heuristic",
  "output_file": "output/mix.wav",
  "output_duration_sec": 312.45,
  "output_duration_timestamp": "5:12",
  "final_gain_db": 0.0,
  "wav_format_validation": {
    "reference": { "path": "...", "samplerate": 48000, "channels": 2, "subtype": "PCM_24", "format": "WAV", "duration_sec": 160.0, "lossless": true },
    "tracks": [ "..." ]
  },
  "tracks": [
    { "path": "/abs/path/01.wav", "title": "Demo 01", "bpm": 124.0, "key": "A minor" }
  ],
  "track_source_zero_in_mix_sec": [0.0, 152.0],
  "transitions": [
    {
      "index": 1,
      "from_title": "Demo 01",
      "to_title": "Demo 02",
      "selected_candidate": "profile",
      "score": 0.8742,
      "source_a_fade_start_sec": 152.0,
      "source_a_cut_sec": 158.0,
      "source_b_cue_sec": 0.0,
      "overlap_sec": 6.0,
      "b_gain_db": -0.4,
      "takeover_overlap_sec": null,
      "b_fade_in_sec": null,
      "b_entry_gain_db": null,
      "pause_sec": 0.0,
      "trim_a_tail_sec": 2.0,
      "mix_transition_start_sec": 152.0,
      "mix_transition_start_timestamp": "2:32",
      "next_track_source_zero_in_mix_sec": 152.0,
      "next_track_source_zero_in_mix_timestamp": "2:32",
      "ranked_candidates": [ "..." ],
      "notes": ["Best technical balance; audition this first.", "balanced candidate"]
    }
  ],
  "snippet_files": ["output/mix_transition_snippets/transition_01_Demo_01_to_Demo_02.wav"],
  "chapter_files": {
    "youtube": "output/mix.chapters.txt",
    "ffmetadata": "output/mix.ffmetadata",
    "cue": "output/mix.cue",
    "tracklist": "output/mix.tracklist.json"
  },
  "broadcast_qa": {
    "integrated_lufs": -12.45,
    "true_peak_dbtp": -1.02,
    "splice_clicks": []
  }
}
```

* `chapter_files` is included only when `--export-chapters` is enabled.
* `broadcast_qa` is included whenever Broadcast QA succeeds (omitted if QA could not run).
* For `natural` junctions, `score` is `null`, `ranked_candidates` is `[]`, and `pause_sec` records the inserted silence.

### 4.2 Two-Track Report (`<base>.weaveshift_mix_report.json`)

Top-level keys: `app`, `schema_version`, `wav_format_validation`, `input_policy`, `recommended_candidate`, `mode`, `profile`, `scoring_config`, `ranked_candidates`, `notes`, `track_a`, `track_b`, `outputs`.

Each item in `outputs[]` records:
* `name`: Candidate label (`vocal_safe`, `beat_aligned`, `quick_cut`, `smooth`, `profile`, `vocal_ducked`, `long_blend`).
* `file`: Rendered audio path (`<base>_<name>.<ext>`).
* `snippet`: Optional snippet path (`<base>_<name>_snippet.<ext>`) or `null`.
* `candidate`: Serialized `TransitionCandidate` dataclass.
* `broadcast_qa`: Per-render `{ "integrated_lufs", "true_peak_dbtp", "splice_clicks" }` when available.

Each item in `ranked_candidates[]` contains:
* `rank`, `name`, `score`, `recommendation` (`"recommended"` or `"alternate"`), `verdict`, `notes`
* `transition`: `a_fade_start_sec`, `a_cut_sec`, `b_cue_sec`, `overlap_sec`, `b_gain_db`, `trim_a_tail_sec`, `new_song_starts_in_mix_sec`, `new_song_starts_in_mix_timestamp`, `track_b_source_cue_timestamp`
* `component_scores`: `vocal_collision_risk`, `beat_alignment`, `energy`, `placement`, `loudness`, `compatibility`

`track_a` and `track_b` contain serialized `AudioAnalysis` metadata (`path`, `duration_sec`, `bpm`, `key`, `camelot`, `rms_dbfs`, `peak_dbfs`, `beats_sec`, `onsets_sec`, `vocal_segments`, `vocal_method`, `analysis_window_start_sec`, `analysis_window_duration_sec`, `energy_curve_points`, `loudness_curve_points`). Raw per-frame curves are intentionally omitted to keep reports small.

### 4.3 Tracklist Sidecar (`<base>.tracklist.json`)

Written by `--export-chapters` (see [Broadcast QA, Chapters & Video Cues](qa-and-chapters.md)):

```json
{
  "title": "weaveshift_demo",
  "source": "weaveshift",
  "tracks": [
    {
      "start": 0.0,
      "end": 152.0,
      "title": "Demo 01",
      "bpm": 124.0,
      "key": "A minor"
    }
  ]
}
```
