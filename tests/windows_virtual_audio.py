"""Exercise installed MeetDesk Windows endpoints (requires soundcard and numpy)."""
import time
from concurrent.futures import ThreadPoolExecutor

import numpy as np
import soundcard as sc


def endpoint(devices, name):
    matches = [d for d in devices if d.name == name or d.name.endswith(f"({name})")]
    if len(matches) != 1:
        raise RuntimeError(f"Expected one {name} endpoint, found {len(matches)}")
    return matches[0]


def main():
    rate = 48000
    speakers = sc.all_speakers()
    output = endpoint(speakers, "MeetDesk Streaming Speakers")
    injection = endpoint(speakers, "MeetDesk Streaming Microphone")
    microphone = endpoint(sc.all_microphones(), "MeetDesk Streaming Microphone")
    loopback = sc.get_microphone(output.id, include_loopback=True)
    if not loopback.isloopback:
        raise RuntimeError("Expected the speaker loopback endpoint")

    def play(device, frequency):
        t = np.arange(rate) / rate
        signal = .1 * np.sin(2 * np.pi * frequency * t)
        device.play(np.column_stack((signal, signal)), rate)

    with ThreadPoolExecutor(max_workers=4) as pool:
        recordings = [pool.submit(d.record, samplerate=rate, numframes=2 * rate)
                      for d in (loopback, microphone)]
        time.sleep(.35)
        for job in (pool.submit(play, output, 997), pool.submit(play, injection, 631)):
            job.result(timeout=6)
        for recording, wanted, other in zip(recordings, (997, 631), (631, 997)):
            pcm = recording.result(timeout=6)[:, 0]
            spectrum = np.abs(np.fft.rfft(pcm))
            def peak(hz):
                center = round(len(pcm) * hz / rate)
                return np.max(spectrum[center-3:center+4])
            if peak(wanted) < len(pcm)*.001 or peak(wanted) < 20 * peak(other):
                raise AssertionError(f"Missing or mixed {wanted} Hz audio")
    print("Passed simultaneous speaker loopback and microphone injection")


if __name__ == "__main__":
    main()
