"""Generate a one-second, interleaved Motion JPEG and PCM AVI using macOS sips."""
import math
from pathlib import Path
import struct
import subprocess
import sys
import tempfile

WIDTH, HEIGHT, FPS, RATE = 64, 48, 12, 48_000
SAMPLES_PER_FRAME = RATE // FPS


def chunk(tag, payload):
    return tag + struct.pack("<I", len(payload)) + payload + bytes(len(payload) % 2)


def stream(kind, codec, scale, rate, length, sample_size, fmt):
    header = struct.pack(
        "<4s4sIHH8I4h", kind, codec, 0, 0, 0, 0, scale, rate, 0, length,
        0, 0xFFFFFFFF, sample_size, 0, 0, WIDTH if kind == b"vids" else 0,
        HEIGHT if kind == b"vids" else 0,
    )
    return chunk(b"LIST", b"strl" + chunk(b"strh", header) + chunk(b"strf", fmt))


def jpeg_at_level(directory, level):
    pixels = bytes([level]) * (WIDTH * HEIGHT * 3)
    bitmap = directory / "source.bmp"
    encoded = directory / "picture.jpg"
    dib = struct.pack("<IiiHHIIiiII", 40, WIDTH, HEIGHT, 1, 24, 0, len(pixels), 0, 0, 0, 0)
    bitmap.write_bytes(struct.pack("<2sIHHI", b"BM", 54 + len(pixels), 0, 0, 54) + dib + pixels)
    subprocess.run(["/usr/bin/sips", "-s", "format", "jpeg", str(bitmap), "--out", str(encoded)],
                   check=True, stdout=subprocess.DEVNULL)
    return encoded.read_bytes()


def main(destination, bit_depth, unsupported_audio):
    stride = bit_depth // 8
    with tempfile.TemporaryDirectory() as scratch:
        pictures = [jpeg_at_level(Path(scratch), level) for level in (32, 200)]
    fmt_video = struct.pack("<IiiHH4sIiiII", 40, WIDTH, HEIGHT, 1, 24, b"MJPG",
                            WIDTH * HEIGHT * 3, 0, 0, 0, 0)
    fmt_audio = struct.pack("<HHIIHH", 1, 1, RATE, RATE * stride, stride, bit_depth)
    avih = struct.pack("<14I", 1_000_000 // FPS, 0, 0, 0x110, FPS, 0, 3 if unsupported_audio else 2,
                       max(stride * SAMPLES_PER_FRAME, *map(len, pictures)), WIDTH, HEIGHT, 0, 0, 0, 0)
    streams = stream(b"vids", b"MJPG", 1, FPS, FPS, 0, fmt_video)
    if unsupported_audio:
        unknown_format = struct.pack("<HHIIHHH", 0x7FFF, 1, RATE, 12, 1, 0, 0)
        streams += stream(b"auds", bytes(4), 1, FPS, FPS, 0, unknown_format)
    streams += stream(b"auds", bytes(4), stride, RATE * stride, RATE, stride, fmt_audio)
    headers = chunk(b"LIST", b"hdrl" + chunk(b"avih", avih) + streams)

    movie = bytearray(b"movi")
    index = bytearray()
    for frame in range(FPS):
        sine = [math.sin(2 * math.pi * 440 * sample / RATE)
                for sample in range(frame * SAMPLES_PER_FRAME, (frame + 1) * SAMPLES_PER_FRAME)]
        if bit_depth == 8:
            pcm = bytes(128 + round(100 * value) for value in sine)
        else:
            pcm = b"".join(struct.pack("<h", round(10_000 * value)) for value in sine)
        packets = [(b"00dc", pictures[frame % 2])]
        if unsupported_audio:
            packets.append((b"01wb", bytes([frame])))
        packets.append((b"02wb" if unsupported_audio else b"01wb", pcm))
        for tag, payload in packets:
            index.extend(struct.pack("<4sIII", tag, 0x10, len(movie), len(payload)))
            movie.extend(chunk(tag, payload))
    destination.write_bytes(chunk(b"RIFF", b"AVI " + headers + chunk(b"LIST", movie) + chunk(b"idx1", index)))


if __name__ == "__main__":
    flags = sys.argv[2:]
    if len(sys.argv) < 2 or any(flag not in ("--8-bit", "--unsupported-audio") for flag in flags):
        sys.exit("Usage: python3 make-mjpeg-avi.py output.avi [--8-bit] [--unsupported-audio]")
    main(Path(sys.argv[1]), 8 if "--8-bit" in flags else 16, "--unsupported-audio" in flags)
