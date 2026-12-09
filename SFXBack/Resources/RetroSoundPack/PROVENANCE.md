# SFX Back — Retro Sound Pack provenance

This pack contains newly synthesized sounds for SFX Back. It evokes short, mechanical and electronic desktop cues without reproducing historical recordings. No Apple audio, historical installer, audio reference recording, third-party sample, or external wavetable was read, listened to as a reference, sampled, copied, or used to generate these files. There are no audio inputs to the generator. The filenames under `SystemSounds/` are compatibility keys expected by SFX Back's built-in mappings, not claims about the source of the audio. This is not an Apple sound pack.

## Files

| Path in pack | Original sound design |
| --- | --- |
| `SystemSounds/dock/drag to trash.aif` | Airy sweep into a low, downward glide |
| `SystemSounds/finder/empty trash.aif` | Five filtered-noise rustles and a descending thud |
| `SystemSounds/system/Shutter.aif` | Two close mechanical clicks with a short noisy tail |
| `SystemSounds/system/Volume Mount.aif` | Ascending three-note chime |
| `SystemSounds/siri/jbl_begin.caf` | Rising two-part chirp, shared by the standard and short start mappings |
| `SystemSounds/siri/jbl_cancel.caf` | Soft descending double glide |
| `SystemSounds/siri/jbl_confirm.caf` | Rising two-tone confirmation |
| `Alerts/Copper Bells.aiff` | Original, softly decaying bell alert |

Seven replacement files cover all eight built-in interface mappings, including all four Siri mappings. The eighth file is a separate AIFF alert. All files are mono, 44.1 kHz, signed 16-bit linear PCM.

## Regenerate and verify

From the repository root, with Python 3.9 or later (standard library only):

```sh
python3 scripts/generate-retro-sound-pack.py
python3 scripts/generate-retro-sound-pack.py --check
```

The [generator](../../../scripts/generate-retro-sound-pack.py) builds the waveforms using integer additive synthesis, pitch sweeps, shaped envelopes and seeded filtered noise. It writes deterministic AIFF/CAF headers and uncompressed PCM without timestamps. `--check` compares exact file bytes without editing files; `--output PATH` lets you render a separate copy. The generator does not use the host system's installed sounds, network, or third-party dependencies.
