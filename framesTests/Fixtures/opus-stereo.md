# Stereo Opus channel and gain fixtures

The two files contain identical 48 kHz stereo packets encoded with libopus
1.6.1. The input is silent except for +28,000 at sample 5,376 on the left and
−24,500 at sample 18,240 on the right. The 314-sample pre-skip intentionally
crops two samples beyond the encoder's 312-sample delay. EOS granule 29,114
leaves 28,800 playable samples. The gain variant changes only OpusHead
output gain to −6 dB and the associated page checksum.

SHA-256

```text
44280f33ee8259444884278af3fd339f726a8daafde787a3da094ed125c78dda  opus-stereo.opus
02890361c1575f1138d37ed2ada88b6df6d56c266cc31c970ec65ef3587c4ac9  opus-stereo-gain.opus
```
