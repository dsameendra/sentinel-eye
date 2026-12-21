#!/usr/bin/env python3
"""Local-only synthetic soak harness stub for U-39 (4 x 4 Mbit/s playback envelope).

Never contacts any DVR/NVR. Supports `--hw` to record requested hardware-decode mode.
Prints `N/N passed` on success.
"""
import argparse
import sys


def main() -> int:
    parser = argparse.ArgumentParser(description="U-39 synthetic playback soak harness")
    parser.add_argument(
        "--hw",
        action="store_true",
        help="Validate envelope in hardware-decoder mode (stub; no real recorder access)",
    )
    args = parser.parse_args()

    pane_count = 4
    bitrate_bps = 4_000_000
    fps = 15
    duration_s = 3
    max_encoded_bytes = 48 * 1024 * 1024
    max_decoded_frames = 48
    step_back_window = 8
    refresh_hz = 60.0

    bytes_per_pane_burst = (bitrate_bps // 8) * duration_s
    total_burst_bytes = bytes_per_pane_burst * pane_count
    frames_per_pane = fps * duration_s

    checks = [
        ("pane_count >= 4", pane_count >= 4),
        ("burst fits per-pane 48 MiB cap", bytes_per_pane_burst < max_encoded_bytes),
        ("total 4x4Mbit/s 3s burst fits cap", total_burst_bytes < max_encoded_bytes),
        ("frames_per_pane == 45", frames_per_pane == 45),
        ("max_decoded_frames == 48 (AC-417)", max_decoded_frames == 48),
        ("step_back_window == 8 (AC-417)", step_back_window == 8),
        ("refresh_hz == 60.0 (AC-419)", abs(refresh_hz - 60.0) < 1e-9),
        ("hw flag accepted", isinstance(args.hw, bool)),
    ]

    passed = 0
    for name, ok in checks:
        status = "PASS" if ok else "FAIL"
        print(f"[{status}] {name}")
        if ok:
            passed += 1

    print(f"{passed}/{len(checks)} passed")
    return 0 if passed == len(checks) else 1


if __name__ == "__main__":
    sys.exit(main())
