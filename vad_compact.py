#!/usr/bin/env python3
"""Local Silero VAD silence compaction helper for Bee Frontier sessions.

Keeps the original stitched `.aac` untouched; outputs a compacted 16kHz MP3 containing
only speech windows (with generous padding + 0.4s zero-silence separators) plus an exact
piecewise timestamp map `compact_s -> orig_s` as JSON on stdout.
"""

from __future__ import annotations

import argparse
import json
import os
import shutil
import subprocess
import sys
import time
from pathlib import Path

import numpy as np
from silero_vad_lite import SileroVAD


def _resolve_ffmpeg() -> str:
    env_bin = os.environ.get("OPENBEE_FFMPEG_BIN", "").strip()
    if env_bin:
        return env_bin
    found = shutil.which("ffmpeg")
    if found:
        return found
    for candidate in ("/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg", "/usr/bin/ffmpeg"):
        if os.path.exists(candidate):
            return candidate
    return "ffmpeg"


FFMPEG_BIN = _resolve_ffmpeg()
SAMPLE_RATE = 16000
WIN_SAMPLES = 512
RESET_EVERY_FRAMES = 937  # reset Silero LSTM every ~30s to prevent saturation on multi-hour audio
GAP_SEPARATOR_SECONDS = 0.4


def decode_pcm(audio_path: Path, highpass: bool = False) -> np.ndarray:
    cmd = [FFMPEG_BIN, "-v", "error", "-i", str(audio_path)]
    if highpass:
        cmd += ["-af", "highpass=f=120"]
    cmd += ["-ac", "1", "-ar", str(SAMPLE_RATE), "-f", "f32le", "pipe:1"]
    proc = subprocess.run(cmd, capture_output=True, check=False)
    if proc.returncode != 0:
        raise RuntimeError(f"ffmpeg decode failed: {proc.stderr.decode('utf-8', 'replace').strip()}")
    return np.frombuffer(proc.stdout, dtype=np.float32).copy()


def normalize_for_vad(pcm: np.ndarray) -> np.ndarray:
    """Per-second RMS boost (up to 45x) so quiet/distant wearable speech hits Silero's sweet spot."""
    blk = SAMPLE_RATE
    n_blk = (len(pcm) + blk - 1) // blk
    padded = np.zeros(n_blk * blk, dtype=np.float32)
    padded[: len(pcm)] = pcm
    blocks = padded.reshape(n_blk, blk)
    rms = np.sqrt(np.mean(blocks * blocks, axis=1) + 1e-12)
    gain = np.where(rms > 0.0005, np.minimum(0.08 / rms, 45.0), 1.0)
    return np.clip((blocks * gain[:, None]).reshape(-1)[: len(pcm)], -1.0, 1.0).astype(np.float32)


def detect_speech_intervals(
    norm_pcm: np.ndarray,
    threshold: float,
    pad_s: float,
    merge_gap_s: float,
) -> list[tuple[float, float]]:
    dur = len(norm_pcm) / float(SAMPLE_RATE)
    vad = SileroVAD(SAMPLE_RATE)
    n_frames = len(norm_pcm) // WIN_SAMPLES
    probs = np.empty(n_frames, dtype=np.float32)
    for i in range(n_frames):
        if i > 0 and (i % RESET_EVERY_FRAMES == 0):
            vad.reset()
        probs[i] = vad.process(memoryview(norm_pcm[i * WIN_SAMPLES : (i + 1) * WIN_SAMPLES]))

    frame_s = WIN_SAMPLES / float(SAMPLE_RATE)
    active = np.where(probs >= threshold)[0]
    intervals: list[list[float]] = []
    for idx in active:
        a = max(0.0, idx * frame_s - pad_s)
        b = min(dur, (idx + 1) * frame_s + pad_s)
        if intervals and a <= intervals[-1][1] + merge_gap_s:
            if b > intervals[-1][1]:
                intervals[-1][1] = b
        else:
            intervals.append([a, b])
    return [(a, b) for a, b in intervals if (b - a) >= 0.25]


def encode_mp3(pcm: np.ndarray, out_path: Path) -> None:
    out_path.parent.mkdir(parents=True, exist_ok=True)
    cmd = [
        FFMPEG_BIN, "-v", "error", "-y",
        "-f", "f32le", "-ar", str(SAMPLE_RATE), "-ac", "1", "-i", "pipe:0",
        "-ac", "1", "-ar", str(SAMPLE_RATE), "-b:a", "24k", "-f", "mp3", str(out_path),
    ]
    proc = subprocess.run(cmd, input=pcm.tobytes(), capture_output=True, check=False)
    if proc.returncode != 0 or not out_path.exists():
        raise RuntimeError(f"ffmpeg mp3 encode failed: {proc.stderr.decode('utf-8', 'replace').strip()}")


def detect_sustained_speech_spans(
    norm_pcm: np.ndarray,
    threshold: float = 0.40,
    min_active_s: float = 0.8,
    merge_gap_s: float = 2.0,
) -> list[list[float]]:
    """Detects sustained human speech clusters (ignoring brief coughs/clicks) for session splitting."""
    dur = len(norm_pcm) / float(SAMPLE_RATE)
    vad = SileroVAD(SAMPLE_RATE)
    n_frames = len(norm_pcm) // WIN_SAMPLES
    probs = np.empty(n_frames, dtype=np.float32)
    for i in range(n_frames):
        if i > 0 and (i % RESET_EVERY_FRAMES == 0):
            vad.reset()
        probs[i] = vad.process(memoryview(norm_pcm[i * WIN_SAMPLES : (i + 1) * WIN_SAMPLES]))

    frame_s = WIN_SAMPLES / float(SAMPLE_RATE)
    active = np.where(probs >= threshold)[0]
    clusters: list[list[float]] = []  # [start_s, end_s, active_s]
    for idx in active:
        a = idx * frame_s
        b = min(dur, (idx + 1) * frame_s)
        if clusters and a <= clusters[-1][1] + merge_gap_s:
            clusters[-1][1] = max(clusters[-1][1], b)
            clusters[-1][2] += frame_s
        else:
            clusters.append([a, b, frame_s])

    return [
        [round(a, 3), round(b, 3)]
        for a, b, act in clusters
        if act >= min_active_s
    ]


def scan_chunks_batch(chunk_paths: list[Path], cache_dir: Path) -> dict[str, dict]:
    cache_dir.mkdir(parents=True, exist_ok=True)
    results: dict[str, dict] = {}
    for path in chunk_paths:
        if not path.exists():
            continue
        size = path.stat().st_size
        ckey = f"{path.stem}_{size}"
        cfile = cache_dir / f"{ckey}.json"
        if cfile.exists():
            try:
                results[str(path)] = json.loads(cfile.read_text(encoding="utf-8"))
                continue
            except Exception:
                pass
        hp_pcm = decode_pcm(path, highpass=True)
        dur = len(hp_pcm) / float(SAMPLE_RATE)
        spans = detect_sustained_speech_spans(normalize_for_vad(hp_pcm)) if dur > 0 else []
        entry = {
            "dur": round(dur, 3),
            "sustained_spans": spans,
        }
        cfile.write_text(json.dumps(entry, ensure_ascii=False), encoding="utf-8")
        results[str(path)] = entry
    return results


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("input_audio", type=Path, nargs="?")
    parser.add_argument("output_mp3", type=Path, nargs="?")
    parser.add_argument("--scan-chunks", type=Path, default=None, help="Cache dir for batch chunk speech-span scan (reads paths JSON from stdin)")
    parser.add_argument("--threshold", type=float, default=0.28)
    parser.add_argument("--pad", type=float, default=2.5)
    parser.add_argument("--merge-gap", type=float, default=6.0)
    parser.add_argument("--min-save-ratio", type=float, default=0.15)
    args = parser.parse_args()

    if args.scan_chunks is not None:
        raw_paths = json.loads(sys.stdin.read() or "[]")
        out = scan_chunks_batch([Path(p) for p in raw_paths], args.scan_chunks)
        print(json.dumps(out, ensure_ascii=False))
        return

    if args.input_audio is None or args.output_mp3 is None:
        parser.error("input_audio and output_mp3 are required unless --scan-chunks is used")

    t0 = time.monotonic()
    raw_pcm = decode_pcm(args.input_audio, highpass=False)
    orig_dur = len(raw_pcm) / float(SAMPLE_RATE)
    if orig_dur <= 0:
        print(json.dumps({"compacted": True, "empty": True, "orig_dur": 0.0, "kept_dur": 0.0, "segments": []}))
        return

    hp_pcm = decode_pcm(args.input_audio, highpass=True)
    norm_pcm = normalize_for_vad(hp_pcm)
    intervals = detect_speech_intervals(
        norm_pcm,
        threshold=args.threshold,
        pad_s=args.pad,
        merge_gap_s=args.merge_gap,
    )

    if not intervals:
        print(json.dumps({
            "compacted": True,
            "empty": True,
            "orig_dur": round(orig_dur, 3),
            "kept_dur": 0.0,
            "saved_pct": 100.0,
            "elapsed_s": round(time.monotonic() - t0, 2),
            "segments": [],
        }))
        return

    kept_dur = sum(b - a for a, b in intervals)
    save_ratio = max(0.0, (orig_dur - kept_dur) / orig_dur)
    if save_ratio < args.min_save_ratio:
        print(json.dumps({
            "compacted": False,
            "empty": False,
            "orig_dur": round(orig_dur, 3),
            "kept_dur": round(kept_dur, 3),
            "saved_pct": round(save_ratio * 100.0, 1),
            "elapsed_s": round(time.monotonic() - t0, 2),
            "segments": [],
        }))
        return

    sep_samples = int(round(GAP_SEPARATOR_SECONDS * SAMPLE_RATE))
    sep_zeros = np.zeros(sep_samples, dtype=np.float32)

    pieces: list[np.ndarray] = []
    segments_map: list[list[float]] = []
    cursor_samples = 0
    total_samples = len(raw_pcm)

    for idx, (a_s, b_s) in enumerate(intervals):
        if idx > 0:
            pieces.append(sep_zeros)
            cursor_samples += sep_samples
        s0 = max(0, min(total_samples, int(round(a_s * SAMPLE_RATE))))
        s1 = max(s0, min(total_samples, int(round(b_s * SAMPLE_RATE))))
        if s1 <= s0:
            continue
        seg_pcm = raw_pcm[s0:s1]
        pieces.append(seg_pcm)
        c_start = cursor_samples / float(SAMPLE_RATE)
        cursor_samples += len(seg_pcm)
        c_end = cursor_samples / float(SAMPLE_RATE)
        segments_map.append([
            round(c_start, 4),
            round(c_end, 4),
            round(s0 / float(SAMPLE_RATE), 4),
            round(s1 / float(SAMPLE_RATE), 4),
        ])

    compacted_pcm = np.concatenate(pieces) if pieces else np.zeros(0, dtype=np.float32)
    compacted_dur = len(compacted_pcm) / float(SAMPLE_RATE)
    encode_mp3(compacted_pcm, args.output_mp3)

    print(json.dumps({
        "compacted": True,
        "empty": False,
        "orig_dur": round(orig_dur, 3),
        "kept_dur": round(compacted_dur, 3),
        "saved_pct": round(max(0.0, (orig_dur - compacted_dur) / orig_dur) * 100.0, 1),
        "elapsed_s": round(time.monotonic() - t0, 2),
        "segments": segments_map,
    }))


if __name__ == "__main__":
    main()
