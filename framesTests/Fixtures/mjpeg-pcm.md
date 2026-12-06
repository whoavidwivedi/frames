# Motion JPEG and PCM AVI

`mjpeg-pcm.avi` is a synthetic one-second RIFF AVI. It has 12 independently
encoded 64 × 48 JPEG pictures at 12 fps and 48,000 mono signed 16-bit PCM
samples at 48 kHz. Video alternates between dark and light gray. Audio is a
440 Hz tone. Each JPEG chunk is followed by 4,000 audio samples. Video frame
timestamps are `n/12` for `n = 0...11`, with EOF at 1 second.

Generate it with `python3 framesTests/Fixtures/make-mjpeg-avi.py output.avi`.
The generator uses macOS `sips` for JPEG encoding. The stored file has SHA-256
`baebbcc802097a3dfddb9bef3b8c3186a3c470bb8cb7eb87c8add702c2473619`.

`mjpeg-pcm8.avi` keeps the same picture timing and uses unsigned 8-bit PCM
centered at 128. The audio test checks the decoded zero, positive peak, and
negative peak before checking native playback. Generate it by appending
`--8-bit` to the command and selecting the corresponding output filename.
The stored 8-bit file has SHA-256
`efc4ba2c38c70a18b61fbe2c7470423e40620f5c474f3029fe360cec24824cbb`.

`mjpeg-audio-alternate.avi` adds a first audio stream with a synthetic
unsupported WAVE tag (0x7FFF) and keeps 16-bit PCM as the second stream.
Generate it with `--unsupported-audio`. The stored file has SHA-256
`eb277baa6a08d4395727bed19f94fbade4d5044f422ba6257e1eda7137d01f75`.
