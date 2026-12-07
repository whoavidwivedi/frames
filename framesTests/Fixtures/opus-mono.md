# Mono Opus in Matroska

The fixture contains an original 440 Hz sine wave encoded with libopus in
20 ms packets at 48 kHz. The Matroska stream has one mono audio track and a
declared duration of 600 ms. Frames uses the platform decoder at runtime.

SHA-256 for `opus-mono.mka`

```text
4f74cee99d8868857da18aeda3596b8db5843af432e5a022c8b2cd17983d9b73
```

The playback regression checks non-silent decoded PCM, native routing without
Metal, clock advancement, and one EOF callback. It does not measure codec
delay, seek preroll, or end trimming.
