![tests](https://github.com/songfilm-ai/weaveshift/actions/workflows/tests.yml/badge.svg)

# WeaveShift

Profile-driven continuous music mix engine for full-mix audio (WAV or MP3).

WeaveShift renders auditionable two-track transitions or builds a full continuous setlist mix from an ordered manifest. It is designed for repeatable, explainable, audio-aware transitions without manually editing every handoff.

> [!NOTE]
> **Project status: v1.1.0 (stable).** WeaveShift runs locally as a CLI or Python library (embedded by [SongFilm](https://github.com/songfilm-ai/songfilm)'s Audio Mix Studio and compatible with [mvdirector](https://github.com/songfilm-ai/mvdirector) Long-Form Mix Mode).

The same engine can be tuned for EDM/workout mixes, vocal trance, lounge/background journeys, jazz/blues sequencing, cinematic background music, or emotional ballad sets.

## What it does

* Builds continuous mixes from full-mix WAV or MP3 sources (mixed `.wav`/`.mp3` setlists allowed when sample rate and channel count match).
* Exports a single output file as `.wav` (default, matching source PCM/float subtype) or `.mp3` (320 kbps) via the `-o` suffix.
* Preserves original timing and pitch by default (no silent resampling or time-stretching).
* Scores transition candidates using vocal safety, beat/onset evidence (with tempo octave folding), energy, perceptual loudness, key/Camelot & BPM compatibility, cue depth, and tail trimming.
* Supports optional Demucs neural vocal separation with a fast heuristic fallback (`--vocal-method auto|heuristic|demucs|none`).
* Ships 8 built-in TOML scoring profiles (`edm`, `smooth`, `vocal_trance`, `vocal_trance_strict`, `lounge`, `jazz`, `heart`, `cinematic`) plus custom profiles via `--scoring-config`.
* Supports per-transition overrides (`quick_cut`, `natural`, `manual`, `handoff`, and more) for exact handoffs that sound better by ear.
* Automatically runs streaming post-render **Broadcast Audio QA** (ITU-R BS.1770-4 integrated LUFS, 4× oversampled True Peak in `dBTP`, and transition splice-click diagnostics) in bounded memory.
* Exports audition snippets (`--make-snippets`), detailed JSON mix reports, synchronized chapter & tracklist sidecars (`--export-chapters`: `.chapters.txt`, `.ffmetadata`, `.cue`, `.tracklist.json`), and video cue sheets (`weaveshift-cues`).

## How it works

```mermaid
flowchart LR
    In["WAV / MP3 tracks\n(+ optional setlist manifest)"] --> Plan["plan.py + audio.py + scoring.py\nValidate parity, analyze outro/intro,\nscore candidates & apply overrides"]
    Plan --> Render["rendering.py\nStitch transitions, cosine soft-duck,\npeak guard & atomic export"]
    Render --> Out["mix.wav / mix.mp3\n+ optional snippets"]
    Out --> QA["broadcast_qa.py\nStreaming LUFS, 4x dBTP,\nsplice-click scan"]
    QA --> Meta["reports.py + chapters.py + cues.py\nJSON reports, YouTube/FFmpeg/CUE/\ntracklist sidecars & cue CSV"]
```

## Quick start

Requires Python 3.11+ and `ffmpeg` on `PATH` (see [Installation](docs/installation.md) for OS-specific steps and optional Demucs setup, or [Docker Usage](docs/docker.md) to run in a container without installing Python or FFmpeg locally).

```bash
git clone https://github.com/songfilm-ai/weaveshift.git
cd weaveshift

python -m venv .venv
source .venv/bin/activate

python -m pip install --upgrade pip
python -m pip install -e ".[dev]"
```

Generate synthetic demo audio (not checked into git):

```bash
python examples/generate_fixtures.py
```

Run a demo setlist mix:

```bash
python -m weaveshift.setlist examples/setlist_example.json \
  -o output/weaveshift_demo.wav \
  --apply-manifest-settings \
  --make-snippets
```

Or run a two-track transition test (appends `_<candidate>` to the `-o` base name, e.g. `output/transition_profile.wav`):

```bash
python -m weaveshift.two_tracks "Track A.wav" "Track B.mp3" \
  -o output/transition.wav \
  --mode profile \
  --profile edm \
  --vocal-method heuristic \
  --make-snippets
```

Use `--vocal-method heuristic` for fast drafting (default for setlist mode) and `--vocal-method demucs` for slower final QA with neural vocal separation (two-track mode defaults to `auto`).

## Documentation

| Guide | Covers |
| --- | --- |
| [Installation](docs/installation.md) | macOS, Windows, Ubuntu/Debian, Fedora setup, optional Demucs, editable install & CLI entry points |
| [Docker Usage](docs/docker.md) | Building and running the lean or Demucs container images, bind mounts, Linux UID/GID, GPU caveats |
| [Manifests, CLI Usage & Audio Policy](docs/manifests-and-audio.md) | Full CLI flag references for setlist/two-track/cues, transition modes, manifest formats, path security rules, WAV/MP3 policy |
| [Scoring Profiles](docs/profiles.md) | All 8 built-in profiles, profile selection guide, custom TOML schema, `--scoring-config` |
| [Per-Transition Overrides](docs/overrides.md) | `--apply-manifest-settings` allowlist, candidate, `natural`, `manual`, and `handoff` overrides & validation bounds |
| [Broadcast QA, Chapters & Video Cues](docs/qa-and-chapters.md) | Streaming BS.1770-4 LUFS / 4× dBTP / splice-click QA, `--export-chapters` sidecars, audition snippets, `weaveshift-cues` CSV schema |
| [Using WeaveShift as a Library](docs/library.md) | Programmatic Python API, public module boundaries, SongFilm / `mvdirector` integration, JSON report schemas |
| [Architecture, Internals & Development](docs/architecture.md) | Layered system design, DSP/scoring/rendering/QA internals, security architecture matrix, test suite map, developer recipes |

## CLI entry points

After `pip install -e .`, three console commands are available (or invoke them with `python -m weaveshift.<module>`):

* `weaveshift-setlist` (`python -m weaveshift.setlist`) — build a continuous mix, snippets, and `.weaveshift_setlist_report.json`.
* `weaveshift-two-tracks` (`python -m weaveshift.two_tracks`) — rank and render candidate transitions between two tracks plus `.weaveshift_mix_report.json`.
* `weaveshift-cues` (`python -m weaveshift.cues`) — generate CSV video cue sheets from source tracks and an optional timeline report.

## Suggested workflow

1. Build and audition with `--vocal-method heuristic`.
2. Iterate on track order and profile settings.
3. Listen to transition snippets first.
4. Use manual or handoff overrides for any transition that sounds better by ear than the automatic candidate.
5. Run a final `--vocal-method demucs` pass if vocal-aware separation helps your material.
6. Use the full mix render (`.wav` or `.mp3`) as the release candidate only after snippets pass.

## Repository layout

```text
weaveshift/
  LICENSE
  README.md
  CHANGELOG.md
  CONTRIBUTING.md
  SECURITY.md
  requirements.txt
  requirements-demucs.txt
  requirements-test.txt
  pyproject.toml
  Dockerfile
  .dockerignore
  .gitignore

  docs/                       # installation, Docker, CLI, profiles, overrides, QA/chapters, library, and architecture guides
  weaveshift/                 # core Python package
    __init__.py
    _cli.py                   # arguments and process plumbing shared by the CLIs
    _paths.py                 # manifest path containment and atomic file writes
    _version.py               # single source of the package version
    audio.py                  # validation, parity, RMS/LUFS curves, tempo/key/vocal analysis
    broadcast_qa.py           # streaming BS.1770-4 LUFS, 4x True Peak, and splice-click QA
    chapters.py               # YouTube, FFmetadata, CUE, and mvdirector tracklist JSON exporters
    cues.py                   # video cue sheet generator (reads CSV/JSON, writes CSV)
    plan.py                   # plan/execute separation, override validation, and timeline math
    profiles.py               # TOML scoring profiles
    rendering.py              # transition rendering, cosine soft-duck, peak guard, WAV/MP3 export
    reports.py                # JSON report builders and schema validation
    scoring.py                # candidate search and two-tier scoring
    setlist.py                # setlist CLI orchestration
    two_tracks.py             # two-track CLI orchestration
    configs/                  # built-in TOML scoring profiles (package data)

  examples/                   # demo setlist manifest, scripts, report excerpt, and fixture generator
    fixtures/                 # generated synthetic demo WAVs (see fixtures/README.md)
  tests/                      # cloudless pytest suite using procedurally generated audio
```

## Attribution

WeaveShift was created by Sherwin Lu.

WeaveShift is released under the MIT License, so you may use it in personal, research, open-source, or commercial projects. If you use WeaveShift publicly, attribution is appreciated:

```text
WeaveShift by Sherwin Lu
```

## License

WeaveShift is released under the MIT License.

You may use, copy, modify, merge, publish, distribute, sublicense, and sell copies of WeaveShift, including in commercial products, as long as the MIT copyright and license notice are preserved.

See `LICENSE` for details.
