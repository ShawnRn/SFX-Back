#!/usr/bin/env python3
"""Render the independently synthesized SFX Back retro pack (Python 3.9+)."""

import argparse
from array import array
from pathlib import Path
import struct
import sys


RATE = 44100
LEVEL = 32768
PHASE = 1 << 32
DEFAULT_OUTPUT = Path(__file__).resolve().parents[1] / "SFXBack/Resources/RetroSoundPack"


def frames(ms):
    return RATE * ms // 1000


def sine(phase):
    # Integer approximation to a sine wave (Bhaskara I, applied per half-cycle).
    # Deliberately do not use a platform math library or read a wavetable file.
    x = (phase >> 15) & 65535
    area = x * (65536 - x)
    magnitude = (16 * area * LEVEL) // (5 * 65536**2 - 4 * area)
    return -magnitude if phase & (PHASE // 2) else magnitude


def soften(x):
    return x * x * (3 * LEVEL - 2 * x) // LEVEL**2


def envelope(i, count, attack, release):
    if i < attack:
        return soften(i * LEVEL // attack)
    remaining = count - 1 - i
    if remaining < release:
        return soften(remaining * LEVEL // release)
    return LEVEL


def tone(mix, start, length, hz, gain, *, end=None, attack=4, release=45,
         harmonics=((1, 100),)):
    start, length = frames(start), frames(length)
    attack, release = frames(attack), frames(release)
    first = hz * PHASE // RATE
    last = (hz if end is None else end) * PHASE // RATE
    phase = 0
    for i in range(length):
        value = sum(sine(phase * harmonic) * weight for harmonic, weight in harmonics)
        mix[start + i] += value * gain * envelope(i, length, attack, release) // (LEVEL * 1000 * 100)
        phase = (phase + first + (last - first) * i // length) % PHASE


def noise(mix, start, length, gain, *, seed, texture, attack=3, release=30):
    start, length = frames(start), frames(length)
    attack, release = frames(attack), frames(release)
    # Xorshift32 and two one-pole filters, all in fixed-point integer math.
    state, low, slow = seed, 0, 0
    for i in range(length):
        state ^= (state << 13) & 0xffffffff
        state ^= state >> 17
        state ^= (state << 5) & 0xffffffff
        white = (state >> 16) - LEVEL
        low += (white - low) * texture // 256
        slow += (low - slow) // 16
        mix[start + i] += (low - slow) * gain * envelope(i, length, attack, release) // (LEVEL * 1000)


def drag():
    mix = [0] * frames(225)
    noise(mix, 0, 116, 560, seed=64, texture=100, attack=8, release=79)
    noise(mix, 75, 91, 450, seed=417, texture=61, attack=4, release=64)
    tone(mix, 74, 131, 298, 392, end=121, attack=3, release=88,
         harmonics=((1, 100), (2, 25), (3, 12)))
    return mix


def empty():
    mix = [0] * frames(416)
    for i, (at, length, gain, texture) in enumerate(((0, 87, 480, 140), (42, 112, 440, 114),
                                                     (117, 115, 520, 86), (172, 130, 370, 97),
                                                     (232, 145, 520, 49))):
        noise(mix, at, length, gain, seed=167 + i * 413, texture=texture,
              attack=7, release=length - 15)
    tone(mix, 230, 150, 187, 290, end=83, attack=5, release=112,
         harmonics=((1, 100), (2, 20)))
    return mix


def shutter():
    mix = [0] * frames(167)
    noise(mix, 0, 34, 740, seed=407, texture=163, attack=1, release=29)
    noise(mix, 39, 47, 580, seed=732, texture=193, attack=1, release=40)
    noise(mix, 68, 68, 330, seed=921, texture=83, attack=1, release=62)
    tone(mix, 1, 44, 1347, 205, end=551, attack=1, release=38,
         harmonics=((1, 100), (2, 22)))
    tone(mix, 40, 53, 818, 210, end=435, attack=1, release=45)
    return mix


def mount():
    mix = [0] * frames(422)
    for at, hz, gain in ((0, 523, 400), (58, 784, 342), (117, 1175, 346)):
        tone(mix, at, 259, hz, gain, attack=7, release=222,
             harmonics=((1, 100), (2, 19), (3, 12), (5, 9)))
    return mix


def voice_begin():
    mix = [0] * frames(216)
    tone(mix, 0, 102, 483, 353, end=713, attack=10, release=76,
         harmonics=((1, 100), (2, 32)))
    tone(mix, 72, 120, 1027, 348, end=1107, attack=6, release=103,
         harmonics=((1, 100), (3, 17)))
    return mix


def voice_cancel():
    mix = [0] * frames(208)
    tone(mix, 0, 125, 665, 445, end=343, attack=6, release=94,
         harmonics=((1, 100), (2, 21)))
    tone(mix, 72, 110, 299, 195, end=199, attack=7, release=87)
    return mix


def voice_confirm():
    mix = [0] * frames(260)
    tone(mix, 0, 124, 750, 365, attack=5, release=105,
         harmonics=((1, 100), (2, 24)))
    tone(mix, 68, 169, 1190, 390, attack=5, release=140,
         harmonics=((1, 100), (2, 26), (4, 8)))
    return mix


def alert():
    mix = [0] * frames(440)
    tone(mix, 0, 375, 595, 460, attack=6, release=348,
         harmonics=((1, 100), (2, 5), (3, 24)))
    tone(mix, 41, 340, 896, 277, attack=15, release=314,
         harmonics=((1, 100), (2, 17), (3, 8)))
    tone(mix, 64, 212, 1523, 143, attack=4, release=194)
    return mix


PACK = {
    "SystemSounds/dock/drag to trash.aif": drag,
    "SystemSounds/finder/empty trash.aif": empty,
    "SystemSounds/system/Shutter.aif": shutter,
    "SystemSounds/system/Volume Mount.aif": mount,
    "SystemSounds/siri/jbl_begin.caf": voice_begin,
    "SystemSounds/siri/jbl_cancel.caf": voice_cancel,
    "SystemSounds/siri/jbl_confirm.caf": voice_confirm,
    "Alerts/Copper Bells.aiff": alert,
}


def pcm(mix):
    # Normalize all sounds to the same moderate peak and retain their original
    # dynamics. The envelopes and trailing guard frames start/end at zero.
    peak = max(abs(value) for value in mix)
    assert peak > 0 and mix[0] == mix[-1] == 0
    samples = array("h", (value * 19660 // peak for value in mix))
    assert samples.itemsize == 2
    if sys.byteorder == "little":
        samples.byteswap()
    return samples.tobytes()


def aiff(data):
    def chunk(name, content):
        return name + struct.pack(">I", len(content)) + content + b"\0" * (len(content) % 2)

    # AIFF stores the sample rate as an 80-bit extended float.
    exponent = RATE.bit_length() - 1
    rate = struct.pack(">HQ", 16383 + exponent, RATE << (63 - exponent))
    comm = chunk(b"COMM", struct.pack(">HIH", 1, len(data) // 2, 16) + rate)
    sound = chunk(b"SSND", struct.pack(">II", 0, 0) + data)
    return chunk(b"FORM", b"AIFF" + comm + sound)


def caf(data):
    def chunk(name, content):
        return name + struct.pack(">q", len(content)) + content

    # CAF lpcm with flags 0 is big-endian signed integer PCM.
    description = struct.pack(">d4sIIIII", RATE, b"lpcm", 0, 2, 1, 1, 16)
    return b"caff" + struct.pack(">HH", 1, 0) + chunk(b"desc", description) + chunk(b"data", b"\0" * 4 + data)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, default=DEFAULT_OUTPUT, help="sound pack destination")
    parser.add_argument("--check", action="store_true", help="verify byte equality without writing files")
    args = parser.parse_args()
    different = []
    for relative, render in PACK.items():
        path = args.output / relative
        encode = caf if path.suffix == ".caf" else aiff
        payload = encode(pcm(render()))
        if args.check:
            if not path.is_file() or path.read_bytes() != payload:
                different.append(relative)
        else:
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(payload)
    if different:
        parser.exit(1, "Missing or different generated files:\n" + "\n".join(different) + "\n")
    print(f"{'Verified' if args.check else 'Rendered'} {len(PACK)} files in {args.output}")


if __name__ == "__main__":
    main()
