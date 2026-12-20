#!/usr/bin/env bash
python -m weaveshift.two_tracks \
  "examples/fixtures/track_01.wav" \
  "examples/fixtures/track_02.wav" \
  -o weaveshift_two_track_demo.wav \
  --mode profile \
  --profile edm \
  --vocal-method heuristic \
  --make-snippets
