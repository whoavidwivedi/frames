# AAC edit fixture

The source is a one-second, 440 Hz stereo tone at 48 kHz with identical
16-bit PCM channels, encoded with macOS `afconvert -f m4af -d aac -b 128000`.
The audio track has 49 AAC-LC access units of 1,024 samples each. A version-zero
`elst` with one unity-rate entry maps 24,000 movie ticks from media time zero.
The movie and media both use 48,000 ticks per second.

The tests mutate the edit duration to exercise complete packets and partial
packet trims, and separately set media time to 2,112 samples to exercise the
system timeline for AAC priming.
