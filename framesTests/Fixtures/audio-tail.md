# Audio tail fixture

`audio-tail.mov` combines the repository's 3.6-second splash video with a generated 48 kHz mono PCM track. The PCM has 187,200 samples. Two 480-sample tone bursts start at sample 4,800 (0.1 seconds) and 182,400 (3.8 seconds). The last burst follows the final picture by 0.2 seconds. The audio track ends at 3.9 seconds.

Regenerate from the repository root with Xcode Swift and a fresh output path.

```sh
swift framesTests/Fixtures/make-audio-tail-fixture.swift assets/frames-splash-1080p.mp4 /tmp/audio-tail.mov
```

The checked-in fixture has SHA-256 `8c4e6580b716bfa94b2d41e28153e78dd22409eb1d1b06c98b522e7a36a67e29`. Regeneration may change container metadata.

`stereo-pcm.mov` uses the same picture and click positions with interleaved stereo 16-bit PCM at 48 kHz.

```sh
swift framesTests/Fixtures/make-audio-tail-fixture.swift assets/frames-splash-1080p.mp4 /tmp/stereo-pcm.mov --stereo-int16
```
