# Opus impulse in Ogg

This file remuxes the elementary Opus packets and OpusHead from
opus-impulse.mka. The input PCM, encoder, peak sample and pre-skip are
described in opus-impulse.md. No re-encoding was performed.

The comment packet spans two pages. Each audio packet is 960 samples.
The comment packet contains a title and language tag.
The final page contains three audio packets and ends at
granule 29,112, trimming 648 of the last packet's 960 samples. The
312-sample pre-skip leaves 28,800 samples.

SHA-256: e1957f02de0434c65f0f0a872ebc3ef7edfaf7bc7134d5aba5b905d116f85456
