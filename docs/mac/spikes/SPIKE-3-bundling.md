# Spike 3: bundling Python, the backend, ffmpeg and go2rtc into a relocatable .app

Branch `mac/spike-bundling`. Code in `mac/spikes/bundling/`. Everything below was run in this session (arm64, macOS 26).

## Decision

**Feasible. Go.** One ad-hoc-signed `.app` (252 MB, about 121 MB as a DMG) runs the unmodified backend plus go2rtc and ffmpeg
from a path with spaces, under `env -i` with `PATH=/usr/bin:/bin`. No Homebrew, system Python, ffmpeg or Docker is used.
Three things must be fixed or decided before shipping (details below): **(1)** PyAV's wheel ships libx264/libx265 (GPL),
**(2)** `go2rtc.py` does not quote paths, and the app's data dir contains a space, **(3)** the backend needs env hooks for binary paths.

Evidence (`mac/spikes/bundling/prove.sh`, run on a fresh copy at `/private/tmp/claude-501/sentinel-spike-6797/x y/`):

```
$ curl http://127.0.0.1:8091/api/status      -> {"go2rtc":true,"streams":{},"hwaccel":"videotoolbox",...}  HTTP 200
$ curl http://127.0.0.1:8091/                -> HTTP 200 text/html; charset=utf-8 2382 bytes
$ codesign --verify --deep --strict (after launch) -> valid on disk / satisfies its Designated Requirement
Mach-O scanned: 201  dependency edges: 790  forbidden references (/opt/homebrew, /usr/local, Python.framework, .venv, /Users): 0
new files written into the bundle during the run: 0
```

Every non-`@loader_path` dependency is `/usr/lib/*` or `/System/Library/Frameworks/*` (plus `/usr/lib/swift/*` for the
launcher). The `/DLC/av/.dylibs/...` strings in the scan are install-IDs (LC_ID_DYLIB) inside PyAV's delocated dylibs, not
load paths. `hdiutil verify` of the DMG: `checksum ... is VALID`.

## Layout and build

`Contents/MacOS/SentinelSpike` (Swift launcher) execs `Contents/Resources/python/bin/python3.14 -I -B -m uvicorn --app-dir Resources/app server:app`.
`settings.ROOT` is `app/..`, so `Resources/{app,web,bin/go2rtc,bin/ffmpeg,bin/ffprobe,python}` works with **no change to app/** for
the code paths. The launcher prepends `Resources/bin` to `PATH` (this covers the backend's `ffmpeg`/`ffprobe` calls and go2rtc's own
`ffmpeg:` sources) and sets `SENTINEL_DATA`. Note `run.sh` calls the data dir `SENTINEL_DATA_DIR` but the backend reads `SENTINEL_DATA`.

- `build.sh`: fetches pinned inputs (`pins.env`, SHA-256 checked), builds ffmpeg (`build-ffmpeg.sh`), installs `requirements.txt` with
  `pip --only-binary=:all:` into the bundled Python (proves every package has a cp314 arm64 wheel), copies the backend from
  `git ls-files app web` only (so `data/`, `.env`, `.git` cannot leak), pre-compiles with `unchecked-hash` pycs, signs, verifies.
- `prove.sh`: relocation, `env -i` launch, curl, post-launch verify, otool scan.
- Build outside `~/Documents` (`BUILD_DIR=...`): iCloud File Provider puts `com.apple.FinderInfo` on the bundle root and codesign
  rejects it ("resource fork, Finder information, or similar detritus not allowed").
- `-I` makes Python ignore `PYTHON*` env vars, so `PYTHONDONTWRITEBYTECODE` does nothing; the launcher passes `-B`. The pycs must be
  hash-based: `cp`/DMG copies change mtimes, and timestamp pycs would then be rewritten into the signed bundle (this happened in an earlier run and broke `codesign --verify`).

## Pinned inputs

| Component | Version | Source | SHA-256 | Licence |
|---|---|---|---|---|
| CPython (python-build-standalone, `install_only_stripped`) | 3.14.11, tag 20261215 | github.com/astral-sh/python-build-standalone | `31560ea435133f1f81691492e56a84471e618ce242a835eb87e24c79c57c993c` (matches the release's SHA256SUMS) | PSF-2.0 (+ bundled OpenSSL Apache-2.0, libffi MIT, sqlite public domain, zlib, xz; ship PBS's licence texts) |
| go2rtc | v1.9.14 `go2rtc_mac_arm64.zip` | github.com/AlexxIT/go2rtc | `919b78adc759d6b3883d1e1b2ac915ac0985bb903ff1897b4d228527bd64690c` (same pin as `run.sh`) | MIT (Go dependencies: ship their notices) |
| ffmpeg source | 9.0.3 | ffmpeg.org/releases/ffmpeg-9.0.3.tar.xz | `ca9648b3add91f598ae8fecdddc18d8e58adc210efff22fd14a3ed39664aa7da` (computed here; ffmpeg publishes only GPG signatures and gpg is not installed, so verify the `.asc` once in CI) | LGPL-2.1+ as configured |

Python wheels (all cp314 arm64 or abi3 arm64, installed with `--only-binary=:all:`; pure-Python ones omitted):

| Wheel | Native code | Licence |
|---|---|---|
| av 18.1.0 | 49 `.so` plus 19 dylibs in `av/.dylibs` (36 MB) | PyAV BSD-3-Clause; **bundled libs below** |
| numpy 2.5.3 | 19 `.so` (34 MB) | BSD-3 AND 0BSD AND MIT AND Zlib AND CC0 (no `.dylibs`, so no libgfortran in this wheel) |
| pydantic_core 2.46.5 | 1 `.so` | MIT |
| uvloop 0.22.1 | 1 `.so` (libuv inside) | MIT (libuv MIT) |
| httptools 0.8.0 | 2 `.so` | MIT |
| watchfiles 1.3.0 | 1 `.so` | MIT |
| websockets 17.1 | 1 `.so` | BSD-3-Clause |
| pycryptodome 3.23.0 | 40 `.so` | BSD / public domain |
| PyYAML 6.0.3 | 1 `.so` | MIT |

PyAV's bundled libraries (`av/.dylibs`, 36 MB): libavcodec/avformat/avfilter/avutil/swscale/swresample/avdevice 62.x, **libx264 (GPL-2+)**,
**libx265 (GPL-2)**, libvpx (BSD), libopus (BSD), libmp3lame (LGPL), libdav1d (BSD-2), libSvtAv1Enc (BSD-3 plus AOM patent grant), libwebp/libsharpyuv (BSD),
libopencore-amrnb/amrwb (Apache-2). PyAV's ffmpeg is configured with `--enable-version3 --enable-libx264 --enable-libx265 ...` and
`av.codec.Codec("libx264","w")` succeeds, so a GPL encoder is live in the app via PyAV.

## ffmpeg: what the backend uses, and the LGPL build

Grep of `app/` (hwaccel, hikrelay, timebase, thumbnails, export) shows the CLI needs only: raw `h264`/`hevc` demuxers and native decoders,
`setts` bitstream filter, `setpts`/`scale`/`crop`/`format=gray` filters, `testsrc2` (lavfi), `rtsp`, `null`, `rawvideo`, `image2`+`mjpeg` encoder,
and encoders `h264_videotoolbox` (macOS path in `hwaccel.py`). Not needed on a Mac: nvenc/vaapi/v4l2m2m. **Only `hwaccel.py`'s `cpu` engine uses `libx264`.**
The export path uses PyAV for an MP4 mux of copied packets (no encoder).

`build-ffmpeg.sh` builds ffmpeg and ffprobe from the pinned tarball under `env -i PATH=/usr/bin:/bin`:

```
--arch=arm64 --cc=clang --disable-gpl --disable-nonfree --disable-version3 --disable-autodetect
--enable-videotoolbox --enable-zlib --disable-doc --disable-ffplay --disable-debug --disable-shared --enable-static
--extra-cflags=-mmacosx-version-min=26.0 --extra-ldflags=-mmacosx-version-min=26.0
```

Result: two static binaries of 22 MB each, linking only libSystem, libz and VideoToolbox/CoreMedia/CoreVideo/CoreFoundation/CoreServices.
Checked with the bundled binary (output in this session):

- `h264_videotoolbox` test encode exactly as `hwaccel.py` runs it: OK; `hevc_videotoolbox`, `mjpeg`, `rtsp`/`null`/`mp4`/`image2` muxers, `setts`, `crop`, `scale`, `setpts`, `testsrc2`: present.
- Thumbnail command (`scale=320:-1 -q:v 5 -update 1`) wrote a JPEG; the timebase command (`crop,format=gray -f rawvideo`) produced exactly 200000 bytes for 50 frames of 100x40;
  the hikrelay chain (`-bsf:v setts -vf setpts -c:v h264_videotoolbox -realtime 1`) from raw HEVC ran clean; `-c copy -f mp4` OK.
- `-c:v libx264`: `Unknown encoder 'libx264'` (expected). `tools/test_export.py` ran 12/12 PASS under the bundled Python with the bundled ffmpeg on PATH.
- Not exercised: the `rtsp` output muxer against go2rtc (the hikrelay push), and go2rtc's `ffmpeg:` transcode source (no camera). Both use only components listed above.

Gap: with no libx264, the `cpu` engine fails its self-test, so a Mac where VideoToolbox encode fails (some VMs) has no H.264 transcode. On Apple Silicon hardware this does not occur
(`/api/status` reported `"hwaccel":"videotoolbox"`). Options if needed: libopenh264 (BSD, Cisco binary download) or leave unsupported. Decoding is software only, as `AGENTS.md` requires.

LGPL obligations (ffmpeg): ship the LGPL-2.1 text and the FFmpeg copyright notice in the app's licences screen, state the version, and make the
corresponding source available (link to the pinned tarball plus `build-ffmpeg.sh`; no patches applied). The static link into separate executables, built from public source with our script,
satisfies the relink requirement. Do not add `--enable-gpl`, libx264 or libx265 to this build.

### The PyAV problem (decision needed)

The pinned `av==18.1.0` wheel is the only GPL component in the bundle: libx264.165 and libx265.216 are loaded by libavcodec at import time. Distributing the DMG means distributing those
under GPL-2, with a source offer, and arguably makes the combination with the backend a GPL question. Remedies, cheapest first:
1. Build PyAV from its sdist against our own LGPL ffmpeg as shared libraries (the bundle then has one ffmpeg build to audit). Needs `pkg-config`, Cython and an ffmpeg `--enable-shared` build; not attempted in this spike.
2. Replace the single PyAV use (`export.py`: MP4 mux of copied packets) with an `ffmpeg -c copy` subprocess. Touches the export path, so ask first (AGENTS.md: export changes are an ask-first item).
3. Ship as GPL and publish source. Not recommended.

## Entitlements (found by experiment)

| Signing | Result |
|---|---|
| `--options runtime`, no entitlements | **Fails**: `dlopen(.../lib-dynload/_socket.cpython-314-darwin.so): ... mapping process and mapped file (non-platform) have different Team IDs` |
| `--options runtime` + `com.apple.security.cs.disable-library-validation` | Works: server, uvloop, numpy, PyAV, pycryptodome, ctypes closures all load |

Ad-hoc signatures have no Team ID, so library validation can never pass; `disable-library-validation` is the one required entitlement (`entitlements.plist`).
Not needed: `allow-unsigned-executable-memory` and `allow-jit`. Verified: ctypes/libffi closures and `qsort` callbacks work; an anonymous `PROT_EXEC` mmap is denied (`PermissionError`), which only a JIT would need.
Python 3.14's experimental JIT is off by default. If the optional enhancer later installs numba (llvmlite JIT), it would need `com.apple.security.cs.allow-jit`.
`disable-library-validation` is also what lets enhancer wheels installed later (unsigned, outside the bundle) load, so those two decisions are linked.
Only the Python executable needs the entitlement in practice, but the script applies it to every nested Mach-O for simplicity; narrow it to `python3.14` in the real build and re-test.
200 nested Mach-O files plus the bundle were signed inside-out with `codesign --force --sign - --options runtime --timestamp=none`. `codesign -dv python3.14`: `flags=0x10002(adhoc,runtime)`, `TeamIdentifier=not set`.
Main executable and the launcher reference `/usr/lib/swift/*` (present on macOS 26).

**Gatekeeper:** an ad-hoc-signed, quarantined DMG download will be blocked on first open (right-click Open or `xattr -dr com.apple.quarantine`). The spike does not test this; document it for users.

## `git` finding

The only caller is `export.app_version()` (`git -C ROOT describe`, 3 s timeout, manifest provenance). On a clean Mac `/usr/bin/git` is a stub that opens the Command Line Tools installer.
Trivial change made in `app/export.py` (behaviour unchanged for `run.sh`, which has `.git`, and Docker, which has none and already answered "unknown"):
`SENTINEL_VERSION` overrides the value, and git is not run when `ROOT/.git` does not exist. Verified with the bundled Python: in this repo `9a0ea5f-dirty`; with `SENTINEL_VERSION=1.2.3`, `1.2.3`; in the bundle, `unknown` without spawning git.
The Mac app should set `SENTINEL_VERSION` to its release version. `tools/test_export.py` still passes (12/12).

## Proposed backend hooks (not in the spike, besides git)

Current behaviour stays the default in each:

- `SENTINEL_FFMPEG` / `SENTINEL_FFPROBE`: a small `binpath.py` returning `os.environ.get(..., "ffmpeg")`, used where `["ffmpeg", ...]` / `["ffprobe", ...]` appear (hwaccel, hikrelay x3, timebase, thumbnails, export). Works today via PATH, so this is hardening, not a blocker. Also set go2rtc's `ffmpeg: {bin: ...}` from it.
- `SENTINEL_GO2RTC`: `go2rtc.BIN = Path(os.environ.get("SENTINEL_GO2RTC") or ROOT/"bin"/"go2rtc")`. Works today because the bundle has `Resources/bin/go2rtc`.
- `SENTINEL_DATA` already exists (`settings.py`); `run.sh` names it `SENTINEL_DATA_DIR` for Docker only.
- **Required: quote paths in `go2rtc.source_for`.** It builds `exec:{sys.executable} {RELAY} ... --settings {SETTINGS_FILE}` unquoted. Tested with the bundled go2rtc:
  unquoted `exec:/.../sp ace/x.sh {output}` fails with `fork/exec /.../sp: no such file or directory`; `exec:"/.../sp ace/x.sh" {output}` runs. `~/Library/Application Support/SentinelEye`
  contains a space, so encrypted streams (the DVR case) would break in the real app. Wrap each path in double quotes; identical behaviour for space-free paths.
- Ports: the launcher passes `SENTINEL_PORT`; go2rtc's `SENTINEL_API_PORT`/`RTSP_PORT`/`WEBRTC_PORT` exist already (the proof sets non-default values so a dev instance on 1984/8554/8555 cannot interfere).

## AI enhancer

Not bundled. Recommendation: on-demand, checksum-verified download into `~/Library/Application Support/SentinelEye` (`models/` for weights, `enhancer-site/` for packages),
reusing the `enhance_models.py` exception to the no-network rule (pinned URLs and SHA-256 already there).
Feasibility: `pip install --dry-run --ignore-installed --target <dir> --only-binary=:all:` with the bundled Python resolved cp314 arm64 wheels for torch 2.14.0, torchvision 0.29.0, opencv-python-headless 5.0.0.93,
pillow, scipy, scikit-image, numba, spandrel, onnxruntime and fast-plate-ocr (nothing downloaded or installed). Download sizes: 228 MB for torch, torchvision, opencv, scipy, scikit-image, numba, onnxruntime, pillow;
about 856 MB unpacked (torch alone 524 MB), plus transitive packages (sympy, networkx, llvmlite, ...). Caveats:
- The resolver picked `numpy 2.5.5` while the bundle pins 2.5.3: install with `-c requirements.txt` so `--target` does not shadow the pinned numpy, and put the site dir after the bundle's on `sys.path`.
- basicsr/facexlib/gfpgan/realesrgan are source builds with a local patch (`tools/install_enhance_deps.sh`); a clean Mac has no compiler or git, so these need prebuilt wheels hosted by us, or a replacement via spandrel (already used for SwinIR).
- The installed wheels are unsigned; they load only because of `disable-library-validation`.

Weights (URLs from `app/enhance_models.py`; licences from each project's repository via `gh api .../license`):

| Weight | Source | Size | Project licence | Notes |
|---|---|---|---|---|
| RealESRGAN_x4plus.pth | xinntao/Real-ESRGAN | 67 MB | BSD-3-Clause | Training data not stated in the repo; fine to download on demand |
| SwinIR-M/-L real-SR (PSNR, GAN) x4, 4 files | JingyunLiang/SwinIR | 67 to 142 MB | Apache-2.0 | |
| GFPGANv1.4.pth, GFPGANv1.3.pth | TencentARC/GFPGAN | 349 MB each | Apache-2.0 **except third-party parts** (GitHub reports "Other") | The repo LICENSE lists NVIDIA StyleGAN2 (non-commercial NVIDIA licence) and DFDNet (CC BY-NC-SA 4.0) components; trained on FFHQ (CC BY-NC-SA images) |
| RestoreFormer.pth | wzhouxiff/RestoreFormer (hosted on the GFPGAN release) | 291 MB | Apache-2.0 | Trained on FFHQ |
| cct_s_v2 / cct_xs_v2 global ONNX plate models + config | ankandrew/cnn-ocr-lp, fast-plate-ocr | 5 MB / 3 MB | MIT | |

The GFPGAN/RestoreFormer weights carry non-commercial dataset and component terms. They are not redistributed by us (the user downloads from the original release), which is the safest posture; do not mirror them in the DMG or our releases.
The ENHANCED label and original-frame rules in `AGENTS.md` are unaffected by where the weights live.

## Sizes

| | Size |
|---|---|
| `SentinelSpike.app` | **252 MB** (`du -sh`) |
| Python runtime plus site-packages | 188 MB (130 MB site-packages: av 43, numpy 34) |
| ffmpeg + ffprobe | 21 MB + 21 MB |
| go2rtc | 18 MB |
| backend (`app/`) + `web/` | 1.1 MB + 1.2 MB |
| DMG, UDZO zlib-9 | 139.8 MB (`hdiutil verify`: checksum VALID) |
| DMG, ULMO (lzma) | **120.7 MB** (needs macOS 10.15+, fine) |

Dropping PyAV (remedy 2) would save about 43 MB uncompressed. Stripping unused stdlib could save more. `ffmpeg` and `ffprobe` could share one binary through a multi-call build if size matters.

## Risks

1. PyAV GPL libs (above). Biggest licence item.
2. Unquoted `exec:` paths and the space in `Application Support` (above). Biggest functional item.
3. Ad-hoc signing: Gatekeeper quarantine on downloaded DMGs; `disable-library-validation` weakens the hardened runtime; no notarisation.
4. First launch of a freshly copied bundle was slow (one run took over 8 s and timed out the first curl; later runs ready in 3 to 7 s). Allow a generous health-check timeout in the app.
5. The ffmpeg tarball hash is trust-on-first-use; verify the upstream GPG signature in CI.
6. go2rtc and ffmpeg children are not yet supervised or reaped by a parent app; killing the launcher stopped go2rtc cleanly in the proof (server shutdown path), but a crash would orphan it. The Swift app needs a process-group kill on exit.
7. Not tested here: Apple-silicon-only assumption (no x86_64 slice), macOS below 26, the optional enhancer actually running, real RTSP/encrypted DVR streams, `rtsp` push into go2rtc.
8. iCloud-synced build directories break signing (use `BUILD_DIR` outside `~/Documents`).
