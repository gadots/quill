#!/usr/bin/env python3
"""Write a click-train WAV for the alignment check.

Each click is a 4 ms burst of a 2 kHz tone, well inside AAC's passband
(a sample-rate square wave would be filtered away by the encoder); clicks are spaced irregularly (1.2 to
1.9 s) so a click can only pair with its own twin on the other track, never a
neighbour. Usage: make_clicks.py OUT.wav [COUNT]
"""
import math
import struct
import sys
import wave

RATE = 48_000
LEAD_IN = 1.0
GAPS = [1.2, 1.5, 1.9, 1.3, 1.7, 1.4, 1.8, 1.25, 1.6, 1.35]


def main() -> None:
    out = sys.argv[1]
    count = int(sys.argv[2]) if len(sys.argv) > 2 else len(GAPS)
    times = []
    t = LEAD_IN
    for i in range(count):
        times.append(t)
        t += GAPS[i % len(GAPS)]
    total = int((t + 1.0) * RATE)

    samples = [0] * total
    burst = int(RATE * 0.004)
    for start in times:
        first = int(start * RATE)
        for i in range(first, min(first + burst, total)):
            n = i - first
            samples[i] = int(28_000 * math.sin(2 * math.pi * 2_000 * n / RATE))

    with wave.open(out, "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(RATE)
        w.writeframes(b"".join(struct.pack("<h", s) for s in samples))
    print(f"{out}: {count} clicks over {t + 1.0:.1f} s")


if __name__ == "__main__":
    main()
