# OpenLog Camera: honest status

| Item | Status |
|---|---|
| Swift/SwiftUI/AVFoundation/Metal source | Written (Sources/). NOT compiled: authored on Linux with no Swift, Xcode or iPhoneOS SDK. Expect a few compile errors on the first Xcode build. |
| OpenLog V1 math (Python) | Written and validated here: tools/validate_math.py, results in Docs/validation_math_log.txt |
| LUTs (.cube, 65^3) x4 | Generated and validated here: tools/validate_luts.py, Docs/validation_luts_log.txt |
| Metal shaders | Written, NOT compiled. Constants mirror the Python reference; no numeric cross-check of the GPU output was possible. |
| XCTest | Written, NOT run (Tests/) |
| GitHub Actions build (.github/workflows/build-ipa.yml) | Written, NOT run. Builds unsigned iphoneos arm64 IPA and runs scripts/verify_ipa.sh |
| IPA | NOT built |
| Device / simulator tests | None performed |
| HEVC/MOV color tag behavior for OpenLog (unspecified transfer) | Unverified. Needs a real recording inspected with ffprobe/mediainfo |
| Resolve/Premiere/FCP automatic interpretation | Unverified |

Not implemented: RGB parade, external-storage recording, bake-in LUT recording, 4K60 custom log claims, horizon level, Dolby Vision.
Known design limits: 10-bit OpenLog from a clean 10-bit HLG ramp keeps 791 of 876 distinct levels (about 9.7% fewer); see validation log.
Chroma is resampled bilinearly then re-subsampled (left co-sited); frame-drop counter is not atomic.

## Build (needs a Mac or macOS CI)
Push this folder to a GitHub repo (public repos get free macOS minutes), run the "Build unsigned IPA" workflow, download the artifact. codemagic.yaml is an alternative.
