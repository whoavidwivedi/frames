"""Add a two-entry QuickTime chapter list to the repository audio-tail fixture.

Run from the repository root:
python3 framesTests/Fixtures/make-quicktime-chapters.py framesTests/Fixtures/audio-tail.mov framesTests/Fixtures/chapters.mov

The new media data precedes the final movie atom, preserving existing sample offsets.
Expected chapters: Opening at 0 seconds and Second chapter at 1 second.
"""

import struct
import sys
from pathlib import Path

def u32(*values):
    return struct.pack(">" + "I" * len(values), *values)

def atom(kind, payload):
    return u32(8 + len(payload)) + kind.encode("ascii") + payload

def atoms(data):
    index = 0
    while index < len(data):
        length, name = struct.unpack_from(">I4s", data, index)
        assert length >= 8 and index + length <= len(data)
        yield name.decode("ascii"), data[index + 8:index + length]
        index += length

source = Path(sys.argv[1]).read_bytes()
layout = list(atoms(source))
assert layout[-1][0] == "moov"
movie = list(atoms(layout[-1][1]))
prefix = source[:-(8 + len(layout[-1][1]))]
labels = [b"Opening", b"Second chapter"]
samples = [struct.pack(">H",len(label))+label for label in labels]
media_offset = len(prefix) + 8
identity = u32(0x10000,0,0,0,0x10000,0,0,0,0x40000000)
chapter_id = 99
movie_timescale = struct.unpack_from(">I", dict(movie)["mvhd"],12)[0]
entry = atom("text", b"\x00"*6 + b"\x00\x01" + bytes(30) + atom("ftab", b"\x00\x01\x00\x01\x00"))
table = atom("stbl",
    atom("stsd",u32(0,1)+entry)
    + atom("stts",u32(0,2,1,1000,1,2600))
    + atom("stsc",u32(0,1,1,2,1))
    + atom("stsz",u32(0,0,2,*map(len,samples)))
    + atom("stco",u32(0,1,media_offset)))
minf = atom("minf", atom("gmhd",atom("gmin",u32(0)+bytes(12)))
            + atom("dinf",atom("dref",u32(0,1)+atom("url ",u32(1)))) + table)
mdia = atom("mdia", atom("mdhd",u32(0,0,0,1000,3600)+struct.pack(">HH",0x15c7,0))
            + atom("hdlr",u32(0,0)+b"text"+bytes(12)+b"Chapter titles\0") + minf)
chapter = atom("trak",atom("tkhd",u32(2,0,0,chapter_id,0,round(movie_timescale*3.6))
                          + bytes(16) + identity + bytes(8)) + mdia)
children = bytearray()
linked = False
for name, data in movie:
    if name == "mvhd":
        data = data[:-4] + u32(chapter_id+1)
    if name == "trak" and not linked:
        data += atom("tref",atom("chap",u32(chapter_id)))
        linked = True
    children += atom(name,data)
assert linked
Path(sys.argv[2]).write_bytes(prefix + atom("mdat",b"".join(samples)) + atom("moov",bytes(children)+chapter))
