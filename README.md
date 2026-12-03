# Tonewell Field

Built for photographing in dangerous places and conflict zones. A free, offline, open-source iPhone and iPad app
that covers every face it finds before you see the photo, lets you cover anything else that could identify a person
or a place, and exports clean photos or encrypted files.

## What it does

- **Faces covered first.** On-device face detection (Apple Vision) covers faces with solid blocks before the first
  preview appears; a second, closer pass finds small and distant faces. Tap a face to uncover or cover it again.
- **Scene covers.** Boxes, ovals, polygons, a brush, text finding (signs, plates, screens), tap a person or object,
  or keep only the chosen people and cover everything else. Covers are burnt into the pixels on the 8×8 block grid of
  the output, so no encoder ever mixes cover and photo pixels. No blur, no mosaic, nothing generated.
- **Clean exports.** Re-encoded from the covered render; GPS, serial numbers, owner name, maker notes, thumbnails and
  edit history removed. Neutral colour correction only; no beauty filters.
- **Batches** of up to 20 photos; every photo must be opened before a batch can be exported.
- **Encrypted files.** Device level (Secure Enclave P-256 key, HPKE, Face ID or passcode) or independent key (a new
  256-bit key per export shown once as 24 BIP-39 words, plus a passphrase; both needed). Format and test vectors:
  [`docs/field/FORMAT.md`](docs/field/FORMAT.md); an independent opener: [`packaging/field/tfenc_open.py`](packaging/field/tfenc_open.py).
- **No network.** The app contains no networking code, no analytics and no tracking. 44 languages.

## Safety warnings

- Automatic face finding can miss faces (profiles, very small or distant faces, shadows, masks, helmets,
  reflections). Always check the whole photo before exporting.
- Not independently security audited. Do not rely on it as your only protection.
- The original photo stays in your photo library (and may be synced to iCloud).
- It cannot stop screen photography, a compromised or seized phone, or forced unlocking.
- Other details (tattoos, clothing, vehicles, buildings, landscapes) can still identify people or places.

## Building

Requires Xcode 27 and iOS 27. The project is generated with XcodeGen from `field/app/project.yml`; it shares the
tone engine and design code of Tonewell (`ipad/app/LRCDF/`). Checks: `packaging/field/check_field.sh` (simulators
only, no network).

## Privacy

Tonewell Field collects nothing and contains no networking code. Privacy policy: [PRIVACY.md](PRIVACY.md).

## What is in this repository

- `field/`: the app (sources, XcodeGen project `field/app/project.yml`, resources).
- `ipad/app/LRCDF/`: the parts of Tonewell that Field compiles (tone engine, design, face geometry, export checks)
  and the project's Core ML tone model `LUTNet2.mlpackage`.
- `packaging/field/`: checks, test-fixture and icon makers, layout tests, and an independent opener for encrypted
  files (`tfenc_open.py`) with BIP-39 test vectors.
- `docs/field/FORMAT.md`: the encrypted file format. `i18n/field/strings.json`: interface text in 44 languages.

The automated checks use test photos that are not part of this repository.

Tonewell (the portrait-retouching app this shares code with) and the LRCDF Lightroom plug-in live at
https://github.com/dinghao581-cyber/LRCDF.

## Licence

See the repository's `LICENSE` and `NOTICE`.
