import math, struct, wave, os

SR = 44100
DUR = 15.0
N = int(SR * DUR)

# 120 BPM Cyberpunk Synthwave Bass (A1 -> F1 -> C2 -> G1, 2s per bar)
BASS_NOTES = [55.00, 43.65, 65.41, 49.00]
ARP_CHORDS = [
    [220.0, 261.63, 329.63, 440.0],
    [174.61, 220.0, 261.63, 349.23],
    [261.63, 329.63, 392.0, 523.25],
    [196.0, 246.94, 293.66, 392.0],
]

CHIMES = [
    (0.05, [440.0, 880.0]),
    (2.00, [523.25, 659.25, 783.99]),
    (6.25, [587.33, 880.0]),
    (7.85, [783.99, 587.33]),  # Cyber waiting alert double-beep
    (10.60, [523.25, 783.99]),
    (13.00, [440.0, 659.25, 880.0]),
]

samples = [0.0] * N

for i in range(N):
    t = i / SR
    bar = int(t / 2.0) % len(BASS_NOTES)
    f_bass = BASS_NOTES[bar]
    chord = ARP_CHORDS[bar]

    # Driving 1/8th-note synthwave bass (every 0.25s)
    bt = t % 0.25
    saw = (2.0 * ((f_bass * t) % 1.0) - 1.0) * 0.4 + math.sin(2 * math.pi * f_bass * t) * 0.6
    bass = saw * math.exp(-bt * 7.5) * 0.20

    # Punchy 4-on-the-floor kick (every 0.5s)
    kt = t % 0.5
    kick = 0.0
    if kt < 0.14:
        kf = 140.0 * math.exp(-kt * 28.0) + 44.0
        kick = math.sin(2 * math.pi * kf * kt) * math.exp(-kt * 18.0) * 0.26

    # Crisp cyber 16th arp shimmer
    step = int(t / 0.125)
    at = t - step * 0.125
    af = chord[step % len(chord)] * 2.0
    arp = math.sin(2 * math.pi * af * t) * math.exp(-at * 18.0) * 0.065

    # Warm neon pad bed
    pad = (math.sin(2 * math.pi * chord[0] * t) + math.sin(2 * math.pi * chord[2] * t)) * 0.045

    fade = min(1.0, t / 0.25) * min(1.0, (DUR - t) / 0.8)
    samples[i] = (bass + kick + arp + pad) * fade

for start_t, freqs in CHIMES:
    for idx, freq in enumerate(freqs):
        t0 = start_t + idx * 0.09
        i0 = int(t0 * SR)
        for j in range(int(0.55 * SR)):
            pos = i0 + j
            if pos >= N:
                break
            dt = j / SR
            env = min(1.0, dt / 0.01) * math.exp(-dt * 7.5)
            samples[pos] += math.sin(2 * math.pi * freq * dt) * env * 0.15

out_path = os.path.join(os.path.dirname(__file__), "bgm.wav")
with wave.open(out_path, "w") as wf:
    wf.setnchannels(1)
    wf.setsampwidth(2)
    wf.setframerate(SR)
    frames = bytearray()
    for s in samples:
        v = max(-0.95, min(0.95, s))
        frames.extend(struct.pack("<h", int(v * 32767)))
    wf.writeframes(frames)

print("CYBER_BGM_READY:", out_path)
