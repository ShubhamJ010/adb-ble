# 0015 — Mirror mic forwarding via shell AudioPolicy and demand gating

- Status: Accepted
- Date: 2026-12-17
- Related: ADR-012 (mirror window), `spec/scrcpy-integration.md` → "Microphone forwarding (Mac mic → phone)"

## Context

Stock scrcpy 5.0.1 has no client-microphone injection (`audio_source=mic` only captures phone → Mac). Users mirroring their phone for voice notes, recorders, or VoIP calls needed the Mac microphone forwarded into Android's microphone capture path without adding an Android background service, BLE opcode, or Codec dependency, and without leaving the macOS microphone indicator active when no Android app is recording.

## Decision

1. **Shell-run `MicInjector` over a dedicated `adb reverse` tunnel:**
   - The Mac launches `in.sj010.adbble.mirror.MicInjector` from the installed APK via `app_process` (`adbble_mic_<hex>`), keeping the Android app service-free and BLE-free.
   - Uses a second `NWListener` + `adb reverse` socket so the 3 scrcpy sockets (video, audio, control) and their accept-order classification stay untouched.
   - Streams raw s16le stereo 48 kHz PCM (`[BE u32 len][payload]`, ~192 KB/s) with no Opus dependency.

2. **Event-driven Android demand gating (`0x01` / `0x00`):**
   - `MicInjector` registers `AudioManager.AudioRecordingCallback` on a `HandlerThread` and watches non-silenced recordings on mic capture presets (`DEFAULT`, `MIC`, `CAMCORDER`, `VOICE_RECOGNITION`, `VOICE_COMMUNICATION`, `UNPROCESSED`, `VOICE_PERFORMANCE`), ignoring its own `REMOTE_SUBMIX` policy stream.
   - `MicInjector` keeps the `AudioPolicy` source `AudioTrack` alive with silence while idle and sends `0x01` / `0x00` over the mic socket so `ScrcpyStreamEngine` only starts `MirrorMicCapture` (`AVAudioEngine`) while an Android app is actively recording.

3. **Jitter absorption, underrun concealment, and glass rim feedback:**
   - `MirrorMicCapture` copies CoreAudio tap buffers off the real-time audio thread onto its serial queue, resamples continuously (`AVAudioConverter`), and reports ~30 Hz perceptual RMS levels (`0...1`).
   - `MicInjector` buffers up to ~240 ms (60 ms pre-roll before `track.play()`, 4-byte frame-aligned overflow, ~4 ms linear fade-out/in on underrun) to prevent Wi-Fi ADB jitter clicks.
   - `MirrorWindowView` (`MirrorMicGlowOverlay`) renders a dark-orange upper-rim glow only while `AVAudioEngine` is linked (`isMicActive`), widening sideways along the upper rim with incoming mic beats.

## Alternatives Considered

- **Modifying scrcpy-server:** Rejected to keep stock scrcpy 5.0.1 untouched and avoid maintaining a custom server fork.
- **Always-on Mac `AVAudioEngine` while mirroring:** Rejected because macOS keeps the microphone privacy indicator lit even when the phone is idle.
- **Cellular (`TELEPHONY_TX`) injection or macOS HFP HF:** Not viable over stock unrooted ADB or macOS `IOBluetooth` (no public HFP HF SCO audio sink API).

## Consequences

- Works for Android 13+ recorders, voice notes, and VoIP apps (`VOICE_COMMUNICATION` / `MIC`).
- Regular carrier/cellular calls (`MODE_IN_CALL` / modem `TELEPHONY_TX`) remain hardware-mic routed on unrooted devices.
- Mic-lane failures are isolated and never interrupt video, phone audio, or control streams.
