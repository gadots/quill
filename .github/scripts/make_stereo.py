#!/usr/bin/env python3
"""Stereo fixtures for the #7 checks, from a mono 16-bit WAV of speech.

Short form: the speech on one channel, the other channel silent — the shape
of a call app that pans a voice to one side of the system track.

    make_stereo.py speech.wav out.wav --side right

Long form: a meeting-length track of silence with the speech on one channel
once a minute, each time at a different offset, so that across the session
it lands on every position relative to the recogniser's ~15 s windows. The
number of times it was inserted goes to stdout; a transcript of the track
must contain the phrase exactly that many times (none lost, none doubled at
a window boundary).

    make_stereo.py speech.wav out.wav --side right --minutes 120

Standard library only, so it runs on any runner image.
"""

import argparse
import array
import sys
import wave


def read_mono(path):
    with wave.open(path, "rb") as w:
        if w.getnchannels() != 1 or w.getsampwidth() != 2:
            sys.exit(f"{path}: need 16-bit mono, got {w.getnchannels()} ch, {8 * w.getsampwidth()}-bit")
        rate = w.getframerate()
        samples = array.array("h", w.readframes(w.getnframes()))
    if sys.byteorder != "little":
        samples.byteswap()
    return rate, samples


def place(block, speech, start, side):
    """Write `speech` into one channel of interleaved stereo `block` at frame `start`."""
    channel = 0 if side == "left" else 1
    first = start * 2 + channel
    block[first:first + 2 * len(speech):2] = speech


def main():
    p = argparse.ArgumentParser()
    p.add_argument("speech")
    p.add_argument("out")
    p.add_argument("--side", choices=["left", "right"], default="right")
    p.add_argument("--minutes", type=int, default=0)
    args = p.parse_args()

    rate, speech = read_mono(args.speech)
    with wave.open(args.out, "wb") as out:
        out.setnchannels(2)
        out.setsampwidth(2)
        out.setframerate(rate)

        if args.minutes <= 0:
            block = array.array("h", bytes(4 * len(speech)))
            place(block, speech, 0, args.side)
            out.writeframes(block.tobytes())
            print(1)
            return

        minute = 60 * rate
        if len(speech) > minute - 10 * rate:
            sys.exit("speech is too long for one insertion per minute")
        inserted = 0
        for k in range(args.minutes):
            block = array.array("h", bytes(4 * minute))
            # 5 s to ~52 s into the minute, stepping by 7 s: a different
            # phase against a 15 s window every time.
            offset = (5 + (k * 7) % 47) * rate
            place(block, speech, offset, args.side)
            out.writeframes(block.tobytes())
            inserted += 1
        print(inserted)


if __name__ == "__main__":
    main()
