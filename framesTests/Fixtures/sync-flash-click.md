# Flash and click synchronization fixture

`sync-flash-click.mov` is a synthetic three-second H.264/PCM reference for
checking the alignment of physical display and speaker output. It contains
90 frames at 30 fps, 320 × 180 pixels, and 144,000 mono Int16 samples at 48 kHz.

| Marker time | First white frame, zero-based | First click sample, zero-based |
| --- | ---: | ---: |
| 0.5 s | 15 | 24,000 |
| 1.5 s | 45 | 72,000 |
| 2.5 s | 75 | 120,000 |

Each white pulse lasts two frames. Each click starts at nonzero amplitude and
decays over 240 samples. Frames and samples outside these markers are black
and silent. AVFoundation decode of the stored file verified the frame count,
white frames, sample count, and click onsets independently of Frames.

Generate a copy with `swift framesTests/Fixtures/make-sync-fixture.swift /tmp/sync-flash-click.mov`.
Encoder output bytes may vary across macOS versions. The SHA-256 of the
checked-in file is
`1a13aa9f19e3f7e0991a262372e0da34d5d57e7049d50eb7c2b10e5b03c9b434`.

Record the screen and speaker on a shared clock, measure from the first
visible white frame to the first audible click, and repeat across runs and
audio routes. Report the capture resolution and output configuration.
