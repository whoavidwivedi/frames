# Mixed Matroska seek fixture

The Opus track and timestamps come from opus-impulse.mka. The video track
repeats the first H.264 keyframe from stereo-pcm.mov at 0, 100, 200, 300,
400, and 500 ms. The original AVC decoder configuration is stored in
CodecPrivate. Each video sample starts a cluster and decodes independently.
This fixture exercises decoded video delivery and Opus playback across
paused seek, live scrubbing, and end of stream.

SHA-256: a0b4ee6bdf716b32b8aeadaa73be6152918418cd09c600977c930d2aaa9242a2
