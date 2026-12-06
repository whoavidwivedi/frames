# Opus impulse in Matroska

`opus-impulse.mka` contains original, synthetic mono PCM encoded with libopus
1.6.1 using `OPUS_APPLICATION_AUDIO`, 48 kHz and 20 ms frames. The 28,800
original signed 16-bit samples are zero except for sample **5,376** (112 ms,
zero-based), whose value is +28,000. Another 960 zero samples flush the
encoder. The file contains 31 Opus packets in seven clusters.

Matroska CodecDelay is 6,500,000 ns, matching the OpusHead pre-skip of 312
samples. SeekPreRoll is 80,000,000 ns. The final packet is in a BlockGroup
with +13,500,000 ns DiscardPadding, equivalent to 648 samples at 48 kHz.
Block timestamps begin at 0 ms and advance by 20 ms. The declared playable
duration is 600 ms.

Offline verification used `opus_decode` on every packet in order, with a fresh
48 kHz mono decoder. The 29,760 untrimmed samples had their largest absolute
sample at **5,688**, with a signed value of +23,181. After removing the
312-sample pre-skip and 648-sample tail padding, the retained PCM contains
28,800 samples and its largest absolute sample is at **5,376**.

SHA-256

```text
4ab6fb7b874615c36f0fed94e71d8f5e32dfbae774df582d9af5e02d4a8a35ee
```
