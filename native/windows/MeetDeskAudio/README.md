# MeetDesk Streaming Audio for Windows

The Windows 11 x64 driver package provides two independently installable root devices.
MeetDeskSpeakers.sys exposes the desktop playback endpoint. MeetDeskMicrophone.sys exposes the recording endpoint and its dedicated playback feed. The render feed is excluded from automatic default endpoint selection. The microphone driver transfers 48 kHz stereo PCM16 between its endpoints through a bounded 100 ms buffer. Starting a stream clears the buffer, underruns produce silence, and overruns discard the oldest samples.

The WaveRT miniports are derived from Microsoft Simple Audio Sample via [VirtualAudioDriver at bb34fba](https://github.com/VirtualDrivers/Virtual-Audio-Driver/tree/bb34fba15faf569a6ae9bdea360bc1cf4821354e). The included LICENSE and THIRD_PARTY_NOTICES.md contain the upstream notices. MeetDesk supplies the driver identities, microphone transport, client routing, setup program and packaging.

Build using an x64 Visual Studio developer shell and the Windows SDK and WDK. From the repository root run:

    powershell -File tools/build-audio-windows.ps1

The script writes the two drivers, INF files, catalogs and installer to bin/audio-driver. Submit the release package for Microsoft driver signing before shipping to standard Windows systems. The separately labeled development ZIP contains locally test-signed binaries and a public test certificate for use in an appropriately configured driver test environment.

Install from Settings → Audio on the host. To verify simultaneous playback capture and microphone injection on a machine with the drivers loaded, run tests/windows_virtual_audio.py using Python with numpy and soundcard installed.
