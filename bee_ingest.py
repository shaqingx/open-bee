#!/usr/bin/env python3
"""Open-Bee Desktop Sync Receiver, Lossless Meeting Extractor, ASR & Minutes Pipeline.

Supports three progressive tiers via `.env` or environment variables:
  1. Archive-only (`OPENBEE_ASR_PROVIDER=none`, default):
     Zero API keys required. Receives sealed `.aac` chunks, `bookmarks.jsonl`, and
     `meetings.jsonl` over LAN/Tailscale and losslessly extracts marked meetings into
     standalone `.aac` files.
  2. Transcript (`OPENBEE_ASR_PROVIDER=doubao` or `openai_whisper`):
     Transcribes whole extracted meetings & voice memos with optional local Silero VAD
     silence compaction, exact wall-clock timestamps, and interleaved highlight bookmarks.
  3. Meeting Minutes (`OPENBEE_LLM_PROVIDER=openai` or `agy`):
     Generates structured Markdown titles & meeting minutes via any OpenAI-compatible
     LLM API (OpenAI, DeepSeek, Gemini, Ollama, etc.) or optional local `agy` CLI.

Usage:
    python3 bee_ingest.py --serve
    python3 bee_ingest.py --no-pull --date 2026-12-19
"""

from __future__ import annotations

import argparse
import atexit
import base64
import datetime as dt
import fcntl
import hashlib
import hmac
import json
import os
import re
import shutil
import signal
import socket
import subprocess
import threading
import time
import urllib.error
import urllib.request
import uuid
from dataclasses import dataclass
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import unquote, urlparse

REPO_ROOT = Path(__file__).resolve().parent


def _load_env_file(path: Path) -> dict[str, str]:
    vals: dict[str, str] = {}
    if not path.exists():
        return vals
    for line in path.read_text(encoding="utf-8").splitlines():
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        k, v = line.split("=", 1)
        vals[k.strip()] = v.strip().strip('"').strip("'")
    return vals


def _bootstrap_dotenv() -> None:
    """Loads `<repo>/.env` into `os.environ` without overriding already-set env vars."""
    for candidate in (REPO_ROOT / ".env", REPO_ROOT / ".env.local"):
        for k, v in _load_env_file(candidate).items():
            os.environ.setdefault(k, v)


_bootstrap_dotenv()


def _env_str(name: str, default: str = "") -> str:
    val = os.environ.get(name)
    return default if val is None else val.strip()


def _env_bool(name: str, default: bool = False) -> bool:
    val = _env_str(name)
    if not val:
        return default
    return val.lower() in ("1", "true", "yes", "on")


def _env_path(name: str, default: Path) -> Path:
    val = _env_str(name)
    if not val:
        return default
    p = Path(val).expanduser()
    return p if p.is_absolute() else (REPO_ROOT / p).resolve()


def _env_optional_path(name: str) -> Path | None:
    val = _env_str(name)
    if not val:
        return None
    p = Path(val).expanduser()
    return p if p.is_absolute() else (REPO_ROOT / p).resolve()


def _resolve_ffmpeg_bin() -> str:
    configured = _env_str("OPENBEE_FFMPEG_BIN")
    if configured:
        return configured
    found = shutil.which("ffmpeg")
    if found:
        return found
    for cand in ("/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg", "/usr/bin/ffmpeg"):
        if os.path.exists(cand):
            return cand
    return "ffmpeg"


IPHONE_UDID = _env_str("OPENBEE_IPHONE_UDID", "")
APP_BUNDLE_ID = _env_str("OPENBEE_IOS_BUNDLE_ID", "dev.openbee.recorder")

AUDIO_ROOT = _env_path("OPENBEE_AUDIO_DIR", Path.home() / "BeeRecordings")
CHUNKS_ROOT = AUDIO_ROOT / "chunks"
SESSIONS_ROOT = AUDIO_ROOT / "sessions"
MEETINGS_ROOT = AUDIO_ROOT / "meetings"
MEMOS_ROOT = AUDIO_ROOT / "memos"
CACHE_ROOT = AUDIO_ROOT / ".asr_cache"
MINUTES_CACHE_ROOT = AUDIO_ROOT / ".minutes_cache"
VAD_CACHE_ROOT = AUDIO_ROOT / ".vad_cache"
BOOKMARKS_LOCAL = AUDIO_ROOT / "bookmarks.jsonl"
MEETINGS_LOCAL = AUDIO_ROOT / "meetings.jsonl"
INGEST_LOCK_PATH = AUDIO_ROOT / ".ingest.lock"

NOTES_BEE_ROOT = _env_path("OPENBEE_NOTES_DIR", AUDIO_ROOT / "notes")
WIKILINK_PREFIX = _env_str("OPENBEE_WIKILINK_PREFIX", "").strip("/")
MEMO_ROUTES_STATE_PATH = AUDIO_ROOT / ".memo_routes.json"
MEMO_ROUTES_CONFIG_PATH = _env_optional_path("OPENBEE_MEMO_ROUTES_CONFIG")
AUTO_GIT_PUSH = _env_bool("OPENBEE_AUTO_GIT_PUSH", False)

FFMPEG_BIN = _resolve_ffmpeg_bin()

DEFAULT_ASR_PROVIDER = _env_str("OPENBEE_ASR_PROVIDER", "none").lower() or "none"
DEFAULT_LLM_PROVIDER = _env_str("OPENBEE_LLM_PROVIDER", "none").lower() or "none"

VOLC_ENV_PATH = _env_optional_path("OPENBEE_VOLC_ENV_PATH") or (Path.home() / ".config/volc-asr.env")
GLOSSARY_PATH = _env_optional_path("OPENBEE_GLOSSARY_PATH")
DOUBAO_FLASH_URL = "https://openspeech.bytedance.com/api/v3/auc/bigmodel/recognize/flash"
DOUBAO_SUBMIT_URL = "https://openspeech.bytedance.com/api/v3/auc/bigmodel/submit"
DOUBAO_QUERY_URL = "https://openspeech.bytedance.com/api/v3/auc/bigmodel/query"

WHISPER_BASE_URL = _env_str("OPENBEE_WHISPER_BASE_URL", "https://api.openai.com/v1").rstrip("/")
WHISPER_API_KEY = _env_str("OPENBEE_WHISPER_API_KEY", _env_str("OPENAI_API_KEY", ""))
WHISPER_MODEL = _env_str("OPENBEE_WHISPER_MODEL", "whisper-1")
WHISPER_LANGUAGE = _env_str("OPENBEE_WHISPER_LANGUAGE", "")

LLM_BASE_URL = _env_str("OPENBEE_LLM_BASE_URL", "https://api.openai.com/v1").rstrip("/")
LLM_API_KEY = _env_str("OPENBEE_LLM_API_KEY", _env_str("OPENAI_API_KEY", ""))
DEFAULT_LLM_MODEL = _env_str("OPENBEE_LLM_MODEL", "gpt-4o-mini")

AGY_BIN = _env_str("OPENBEE_AGY_BIN") or shutil.which("agy") or str(Path.home() / ".local/bin/agy")
DEFAULT_AGY_MODEL = _env_str("OPENBEE_AGY_MODEL", "gemini-2.5-flash")
PROMPT_PATH = _env_path("OPENBEE_PROMPT_PATH", REPO_ROOT / "prompts/minutes_default.txt")

ADTS_SAMPLE_RATES = [
    96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050,
    16000, 12000, 11025, 8000, 7350, 0, 0, 0,
]

FILENAME_RE = re.compile(r"^bee_(\d{8})_(\d{6})(?:_(\w+))?(?:_\d+)?\.aac$")
DATE_DIR_RE = re.compile(r"^\d{4}-\d{2}-\d{2}$")
SESSION_GAP_SECONDS = 180.0          # 3 minutes physical BLE gap (fallback when VAD unavailable)
SPEECH_GAP_SPLIT_SECONDS = 600.0     # 10 minutes real human-speech silence -> split into new session
MAX_SESSION_SPAN_SECONDS = 18000.0   # 5 hours safety cap (never splits 2-3h meetings)
VAD_SPLIT_EFFECTIVE_DATE = "2026-01-01"
MIN_CHUNK_BYTES = 2048               # skip tiny <2KB regular mute-click glitches
MIN_MEMO_BYTES = 1800                # keep >=0.5s voice memos
MIN_REGULAR_DURATION_S = 2.5         # regular chunks: >= 3s (filters 00:00 / 00:01 / 00:02)
MIN_MEMO_DURATION_S = 0.5            # voice memos: >= 1s (filters 00:00 empty holds only)

LAN_SYNC_DEFAULT_PORT = int(_env_str("OPENBEE_PORT", "18820") or "18820")
LAN_SYNC_BONJOUR_TYPE = "_beerecorder._tcp"
LAN_SYNC_MAX_UPLOAD_BYTES = 50 * 1024 * 1024
DEVICE_SECRETS_PATH = _env_path("OPENBEE_SECRETS_PATH", REPO_ROOT / "device_secrets.json")
VAD_VENV_PYTHON = _env_path("OPENBEE_VAD_PYTHON", REPO_ROOT / ".venv-vad/bin/python")
VAD_COMPACT_SCRIPT = REPO_ROOT / "vad_compact.py"
VAD_MIN_SESSION_SECONDS = 90.0


@dataclass
class AudioChunk:
    path: Path
    date_str: str
    start_dt: dt.datetime
    duration_s: float
    size_bytes: int
    is_memo: bool

    @property
    def start_epoch(self) -> float:
        return self.start_dt.timestamp()

    @property
    def end_epoch(self) -> float:
        return self.start_epoch + self.duration_s

    @property
    def end_dt(self) -> dt.datetime:
        return dt.datetime.fromtimestamp(self.end_epoch)


@dataclass
class Utterance:
    abs_start: float
    abs_end: float
    text: str
    speaker: str = ""


@dataclass
class Bookmark:
    ts_str: str
    epoch_s: float
    source: str
    active_file: str | None = None


@dataclass
class MeetingMarker:
    meeting_id: str
    date_str: str
    start_epoch: float
    end_epoch: float
    start_dt: dt.datetime
    end_dt: dt.datetime
    segments: list[tuple[float, float]]
    source: str = "manual_button"

    def overlaps_range(self, start_ep: float, end_ep: float, pad_s: float = 0.5) -> bool:
        for seg_s, seg_e in self.segments:
            if end_ep >= (seg_s - pad_s) and start_ep <= (seg_e + pad_s):
                return True
        return False


def scan_adts_duration(path: Path) -> float:
    data = path.read_bytes()
    n = len(data)
    i = 0
    frames = 0
    sr = 16000
    while i + 7 <= n:
        if data[i] == 0xFF and (data[i + 1] & 0xF0) == 0xF0:
            flen = ((data[i + 3] & 0x03) << 11) | (data[i + 4] << 3) | ((data[i + 5] >> 5) & 0x07)
            if flen >= 7 and i + flen <= n:
                if frames == 0:
                    sr_idx = (data[i + 2] >> 2) & 0x0F
                    if sr_idx < len(ADTS_SAMPLE_RATES) and ADTS_SAMPLE_RATES[sr_idx] > 0:
                        sr = ADTS_SAMPLE_RATES[sr_idx]
                frames += 1
                i += flen
                continue
        i += 1
    return (frames * 1024.0) / max(sr, 1)


def parse_chunk(path: Path) -> AudioChunk | None:
    m = FILENAME_RE.match(path.name)
    if not m:
        return None
    day_part, time_part, tag = m.group(1), m.group(2), (m.group(3) or "")
    is_memo = (tag == "memo")
    size = path.stat().st_size
    min_bytes = MIN_MEMO_BYTES if is_memo else MIN_CHUNK_BYTES
    if size < min_bytes:
        return None
    start_dt = dt.datetime.strptime(f"{day_part}_{time_part}", "%Y%m%d_%H%M%S")
    dur = scan_adts_duration(path)
    min_dur = MIN_MEMO_DURATION_S if is_memo else MIN_REGULAR_DURATION_S
    if dur < min_dur:
        return None
    date_str = f"{day_part[:4]}-{day_part[4:6]}-{day_part[6:8]}"
    return AudioChunk(
        path=path,
        date_str=date_str,
        start_dt=start_dt,
        duration_s=dur,
        size_bytes=size,
        is_memo=is_memo,
    )


def format_duration(seconds: float) -> str:
    total = int(round(max(seconds, 0)))
    h, rem = divmod(total, 3600)
    m, s = divmod(rem, 60)
    if h > 0:
        return f"{h}:{m:02d}:{s:02d}"
    return f"{m:02d}:{s:02d}"


# --- Stage 1: Wireless Pull from iPhone via devicectl -----------------------

def _run_devicectl(args: list[str], timeout: int = 30) -> subprocess.CompletedProcess[str]:
    cmd = ["xcrun", "devicectl"] + args
    return subprocess.run(cmd, capture_output=True, text=True, timeout=timeout, check=False)


def pull_from_iphone(target_date: str | None = None, device_udid: str | None = None) -> tuple[int, int]:
    """Optionally pulls sealed `.aac` files and metadata from a paired iPhone via Xcode `devicectl`."""
    udid = (device_udid if device_udid is not None else IPHONE_UDID).strip()
    if not udid:
        print("[pull] 未配置 OPENBEE_IPHONE_UDID，跳过 devicectl 拉取（建议使用 --serve 局域网同步）。", flush=True)
        return 0, 0
    if not shutil.which("xcrun"):
        print("[pull] 当前系统未安装 Xcode xcrun，跳过 devicectl 拉取。", flush=True)
        return 0, 0

    CHUNKS_ROOT.mkdir(parents=True, exist_ok=True)
    MEMOS_ROOT.mkdir(parents=True, exist_ok=True)

    bm_pulled = 0
    bm_res = _run_devicectl([
        "device", "copy", "from",
        "--device", udid,
        "--domain-type", "appDataContainer",
        "--domain-identifier", APP_BUNDLE_ID,
        "--source", "Documents/bookmarks.jsonl",
        "--destination", str(BOOKMARKS_LOCAL),
    ])
    if bm_res.returncode == 0 and BOOKMARKS_LOCAL.exists():
        bm_pulled = sum(1 for ln in BOOKMARKS_LOCAL.read_text(encoding="utf-8").splitlines() if ln.strip())

    _run_devicectl([
        "device", "copy", "from",
        "--device", udid,
        "--domain-type", "appDataContainer",
        "--domain-identifier", APP_BUNDLE_ID,
        "--source", "Documents/meetings.jsonl",
        "--destination", str(MEETINGS_LOCAL),
    ])

    ls_days = _run_devicectl([
        "device", "info", "files",
        "--device", udid,
        "--domain-type", "appDataContainer",
        "--domain-identifier", APP_BUNDLE_ID,
        "--subdirectory", "Documents/Recordings",
    ])
    if ls_days.returncode != 0:
        print("[pull] 无法无线连接 iPhone（离线或锁屏休眠），跳过拉取。", flush=True)
        return 0, bm_pulled

    day_folders = sorted(set(re.findall(r"\b(\d{4}-\d{2}-\d{2})\b", ls_days.stdout)))
    if target_date:
        day_folders = [d for d in day_folders if d == target_date]

    pulled_files = 0
    for day in day_folders:
        ls_files = _run_devicectl([
            "device", "info", "files",
            "--device", udid,
            "--domain-type", "appDataContainer",
            "--domain-identifier", APP_BUNDLE_ID,
            "--subdirectory", f"Documents/Recordings/{day}",
        ])
        if ls_files.returncode != 0:
            continue

        entries: list[tuple[str, str]] = []
        for line in ls_files.stdout.splitlines():
            m = re.match(r"^(bee_\d{8}_\d{6}[^\s]*\.aac)\s+.+?\s+(\d+(?:\.\d+)?\s*(?:bytes|KB|MB))\s+", line.strip())
            if m:
                entries.append((m.group(1), m.group(2)))

        if not entries:
            continue

        day_chunk_dir = CHUNKS_ROOT / day
        day_memo_dir = MEMOS_ROOT / day
        day_chunk_dir.mkdir(parents=True, exist_ok=True)
        day_memo_dir.mkdir(parents=True, exist_ok=True)

        entries.sort(key=lambda x: x[0])
        latest_name = entries[-1][0]
        for fname, size_str in entries:
            if "bytes" in size_str:
                try:
                    if int(size_str.split()[0]) < MIN_CHUNK_BYTES:
                        continue
                except ValueError:
                    pass

            dest_dir = day_memo_dir if "_memo." in fname else day_chunk_dir
            dest = dest_dir / fname
            if dest.exists() and dest.stat().st_size >= MIN_CHUNK_BYTES and fname != latest_name:
                continue

            tmp_dest = dest.with_suffix(".aac.tmp")
            cp = _run_devicectl([
                "device", "copy", "from",
                "--device", udid,
                "--domain-type", "appDataContainer",
                "--domain-identifier", APP_BUNDLE_ID,
                "--source", f"Documents/Recordings/{day}/{fname}",
                "--destination", str(tmp_dest),
            ], timeout=45)
            if cp.returncode == 0 and tmp_dest.exists():
                new_size = tmp_dest.stat().st_size
                if not dest.exists() or dest.stat().st_size != new_size:
                    shutil.move(str(tmp_dest), str(dest))
                    pulled_files += 1
                else:
                    tmp_dest.unlink(missing_ok=True)
            else:
                tmp_dest.unlink(missing_ok=True)

    print(f"[pull] 从 iPhone 无线同步完成：更新 {pulled_files} 个音频分片，读取 {bm_pulled} 条重点时间戳。", flush=True)
    return pulled_files, bm_pulled


def _parse_bookmarks_state(raw_text: str) -> tuple[dict[int, dict], dict[int, dict]] | None:
    """Parses `bookmarks.jsonl` into `(active_by_epoch_ms, tombstones_by_epoch_ms)`.
    Supports backward-compatible tombstone lines: `{"epoch_ms": ..., "deleted": true, "deleted_at_ms": ...}`.
    Returns `None` if malformed JSON is encountered.
    """
    active: dict[int, dict] = {}
    tombstones: dict[int, dict] = {}
    for line in raw_text.splitlines():
        line = line.strip()
        if not line:
            continue
        try:
            obj = json.loads(line)
            if not isinstance(obj, dict):
                return None
            epoch_ms = int(obj["epoch_ms"])
        except Exception:
            return None
        if obj.get("deleted") is True:
            del_ts = int(obj.get("deleted_at_ms") or epoch_ms)
            prev_t = tombstones.get(epoch_ms)
            if prev_t is None or del_ts >= int(prev_t.get("deleted_at_ms") or 0):
                tombstones[epoch_ms] = {"epoch_ms": epoch_ms, "deleted": True, "deleted_at_ms": del_ts}
            active.pop(epoch_ms, None)
        else:
            if epoch_ms not in tombstones:
                active[epoch_ms] = obj
    return active, tombstones


def merge_bookmarks_jsonl(existing_text: str, incoming_text: str) -> tuple[str, int, set[str], bool] | None:
    """Merges incoming bookmarks with existing server state by `epoch_ms` + tombstones.
    Returns `(merged_jsonl_text, active_count, changed_dates, changed_any)` or `None` if incoming is malformed.
    """
    inc = _parse_bookmarks_state(incoming_text)
    if inc is None:
        return None
    ex = _parse_bookmarks_state(existing_text) if existing_text.strip() else ({}, {})
    if ex is None:
        ex = ({}, {})

    ex_active, ex_tomb = ex
    inc_active, inc_tomb = inc

    merged_tomb: dict[int, dict] = dict(ex_tomb)
    for k, v in inc_tomb.items():
        prev = merged_tomb.get(k)
        if prev is None or int(v.get("deleted_at_ms") or 0) >= int(prev.get("deleted_at_ms") or 0):
            merged_tomb[k] = v

    merged_active: dict[int, dict] = {}
    for k, v in ex_active.items():
        if k not in merged_tomb:
            merged_active[k] = v
    for k, v in inc_active.items():
        if k not in merged_tomb:
            merged_active[k] = v

    def _day_map(items: dict[int, dict]) -> dict[str, set[int]]:
        out: dict[str, set[int]] = {}
        for k, obj in items.items():
            ts = str(obj.get("ts") or "")
            day = ts[:10] if (len(ts) >= 10 and DATE_DIR_RE.match(ts[:10])) else dt.datetime.fromtimestamp(k / 1000.0).strftime("%Y-%m-%d")
            out.setdefault(day, set()).add(k)
        return out

    old_days = _day_map(ex_active)
    new_days = _day_map(merged_active)
    changed_dates = {d for d in (old_days.keys() | new_days.keys()) if old_days.get(d, set()) != new_days.get(d, set())}

    lines: list[str] = []
    for k in sorted(merged_active.keys()):
        lines.append(json.dumps(merged_active[k], ensure_ascii=False, sort_keys=True, separators=(",", ":")))
    for k in sorted(merged_tomb.keys()):
        lines.append(json.dumps(merged_tomb[k], ensure_ascii=False, sort_keys=True, separators=(",", ":")))
    merged_text = ("\n".join(lines) + "\n") if lines else ""
    changed_any = (merged_active.keys() != ex_active.keys()) or (merged_tomb.keys() != ex_tomb.keys()) or bool(changed_dates)
    return merged_text, len(merged_active), changed_dates, changed_any


def _meeting_active_ts(obj: dict) -> int:
    try:
        return int(obj.get("updated_at_ms") or obj.get("end_epoch_ms") or 0)
    except Exception:
        return 0


def _parse_meetings_state(raw_text: str) -> tuple[dict[str, dict], dict[str, dict]] | None:
    """Parses `meetings.jsonl` into `(active_by_id, tombstones_by_id)`.
    Supports backward-compatible tombstones `{"id": "...", "deleted": true, "deleted_at_ms": ...}`
    and trash-restore timestamp arbitration (`updated_at_ms > deleted_at_ms`).
    """
    active: dict[str, dict] = {}
    tombstones: dict[str, dict] = {}
    for line in raw_text.splitlines():
        line = line.strip()
        if not line:
            continue
        try:
            obj = json.loads(line)
            if not isinstance(obj, dict):
                return None
        except Exception:
            return None

        if obj.get("deleted") is True:
            mid = str(obj.get("id") or "").strip()
            if not mid:
                continue
            del_ts = int(obj.get("deleted_at_ms") or 0)
            prev_t = tombstones.get(mid)
            if prev_t is None or del_ts >= int(prev_t.get("deleted_at_ms") or 0):
                tombstones[mid] = {"id": mid, "deleted": True, "deleted_at_ms": del_ts}
            if mid in active and del_ts >= _meeting_active_ts(active[mid]):
                active.pop(mid, None)
        else:
            try:
                start_ms = int(obj["start_epoch_ms"])
                end_ms = int(obj["end_epoch_ms"])
            except Exception:
                return None
            if end_ms <= start_ms:
                continue
            mid = str(obj.get("id") or "").strip() or f"{start_ms}_{end_ms}"
            act_ts = _meeting_active_ts(obj)
            prev_t = tombstones.get(mid)
            if prev_t is not None and int(prev_t.get("deleted_at_ms") or 0) >= act_ts:
                continue
            if prev_t is not None and act_ts > int(prev_t.get("deleted_at_ms") or 0):
                tombstones.pop(mid, None)
            prev_a = active.get(mid)
            if prev_a is None or act_ts >= _meeting_active_ts(prev_a):
                active[mid] = obj
    return active, tombstones


def merge_meetings_jsonl(existing_text: str, incoming_text: str) -> tuple[str, int, set[str], bool] | None:
    """Merges incoming meetings with existing server state by `id` + timestamp-arbitrated tombstones.
    Returns `(merged_jsonl_text, active_count, added_or_updated_dates, changed_any)` or `None` if malformed.
    """
    inc = _parse_meetings_state(incoming_text)
    if inc is None:
        return None
    ex = _parse_meetings_state(existing_text) if existing_text.strip() else ({}, {})
    if ex is None:
        ex = ({}, {})

    ex_active, ex_tomb = ex
    inc_active, inc_tomb = inc

    all_ids = ex_active.keys() | ex_tomb.keys() | inc_active.keys() | inc_tomb.keys()
    merged_active: dict[str, dict] = {}
    merged_tomb: dict[str, dict] = {}

    for mid in all_ids:
        best_a: dict | None = None
        for cand in (ex_active.get(mid), inc_active.get(mid)):
            if cand is not None:
                if best_a is None or _meeting_active_ts(cand) >= _meeting_active_ts(best_a):
                    best_a = cand

        best_t: dict | None = None
        for cand in (ex_tomb.get(mid), inc_tomb.get(mid)):
            if cand is not None:
                if best_t is None or int(cand.get("deleted_at_ms") or 0) >= int(best_t.get("deleted_at_ms") or 0):
                    best_t = cand

        if best_a is not None and best_t is not None:
            if int(best_t.get("deleted_at_ms") or 0) >= _meeting_active_ts(best_a):
                merged_tomb[mid] = best_t
            else:
                merged_active[mid] = best_a
        elif best_t is not None:
            merged_tomb[mid] = best_t
        elif best_a is not None:
            merged_active[mid] = best_a

    added_dates: set[str] = set()
    for mid, obj in merged_active.items():
        old_obj = ex_active.get(mid)
        if old_obj is None or json.dumps(old_obj, sort_keys=True) != json.dumps(obj, sort_keys=True):
            start_ms = int(obj["start_epoch_ms"])
            added_dates.add(dt.datetime.fromtimestamp(start_ms / 1000.0).strftime("%Y-%m-%d"))

    lines: list[str] = []
    for mid, obj in sorted(merged_active.items(), key=lambda kv: (int(kv[1]["start_epoch_ms"]), kv[0])):
        lines.append(json.dumps(obj, ensure_ascii=False, sort_keys=True, separators=(",", ":")))
    for mid in sorted(merged_tomb.keys()):
        lines.append(json.dumps(merged_tomb[mid], ensure_ascii=False, sort_keys=True, separators=(",", ":")))
    merged_text = ("\n".join(lines) + "\n") if lines else ""
    changed_any = (
        merged_active.keys() != ex_active.keys()
        or merged_tomb.keys() != ex_tomb.keys()
        or bool(added_dates)
    )
    return merged_text, len(merged_active), added_dates, changed_any


def load_bookmarks() -> list[Bookmark]:
    bookmarks: list[Bookmark] = []
    if BOOKMARKS_LOCAL.exists():
        parsed = _parse_bookmarks_state(BOOKMARKS_LOCAL.read_text(encoding="utf-8", errors="ignore"))
        if parsed is not None:
            active, _ = parsed
            for epoch_ms, obj in active.items():
                bookmarks.append(Bookmark(
                    ts_str=obj.get("ts", ""),
                    epoch_s=epoch_ms / 1000.0,
                    source=obj.get("source", "unknown"),
                    active_file=obj.get("active_file"),
                ))
    bookmarks.sort(key=lambda b: b.epoch_s)
    return bookmarks


def load_meetings() -> list[MeetingMarker]:
    meetings: list[MeetingMarker] = []
    if MEETINGS_LOCAL.exists():
        parsed = _parse_meetings_state(MEETINGS_LOCAL.read_text(encoding="utf-8", errors="ignore"))
        if parsed is not None:
            active, _ = parsed
            for dedup_key, obj in active.items():
                try:
                    start_ms = int(obj["start_epoch_ms"])
                    end_ms = int(obj["end_epoch_ms"])
                    if end_ms <= start_ms:
                        continue
                    start_ep = start_ms / 1000.0
                    end_ep = end_ms / 1000.0
                    raw_segs = obj.get("segments")
                    segs: list[tuple[float, float]] = []
                    if isinstance(raw_segs, list):
                        for item in raw_segs:
                            try:
                                s_ms = int(item["start_epoch_ms"])
                                e_ms = int(item["end_epoch_ms"])
                                if e_ms > s_ms:
                                    segs.append((s_ms / 1000.0, e_ms / 1000.0))
                            except Exception:
                                continue
                    if not segs:
                        segs = [(start_ep, end_ep)]
                    segs.sort(key=lambda x: x[0])
                    start_ep = segs[0][0]
                    end_ep = segs[-1][1]
                    start_dt = dt.datetime.fromtimestamp(start_ep)
                    end_dt = dt.datetime.fromtimestamp(end_ep)
                    meetings.append(MeetingMarker(
                        meeting_id=dedup_key,
                        date_str=start_dt.strftime("%Y-%m-%d"),
                        start_epoch=start_ep,
                        end_epoch=end_ep,
                        start_dt=start_dt,
                        end_dt=end_dt,
                        segments=segs,
                        source=str(obj.get("source") or "manual_button"),
                    ))
                except Exception:
                    continue
    meetings.sort(key=lambda m: m.start_epoch)
    return meetings


def iter_adts_frames(data: bytes) -> list[tuple[int, int, float]]:
    """Returns [(offset, length, frame_duration_s), ...] for every valid ADTS frame in `data`."""
    n = len(data)
    i = 0
    out: list[tuple[int, int, float]] = []
    while i + 7 <= n:
        if data[i] == 0xFF and (data[i + 1] & 0xF0) == 0xF0:
            flen = ((data[i + 3] & 0x03) << 11) | (data[i + 4] << 3) | ((data[i + 5] >> 5) & 0x07)
            if flen >= 7 and i + flen <= n:
                sr_idx = (data[i + 2] >> 2) & 0x0F
                sr = ADTS_SAMPLE_RATES[sr_idx] if sr_idx < len(ADTS_SAMPLE_RATES) and ADTS_SAMPLE_RATES[sr_idx] > 0 else 16000
                out.append((i, flen, 1024.0 / float(sr)))
                i += flen
                continue
        i += 1
    return out


def collect_chunks_for_meeting(meeting: MeetingMarker) -> list[AudioChunk]:
    """Loads all regular chunks overlapping any active segment of `meeting` (handles breaks & midnight crossings)."""
    candidate_days: set[str] = set()
    for seg_s, seg_e in meeting.segments:
        s_dt = dt.datetime.fromtimestamp(seg_s)
        e_dt = dt.datetime.fromtimestamp(seg_e)
        cur = s_dt.date()
        end_d = e_dt.date()
        while cur <= end_d:
            candidate_days.add(cur.strftime("%Y-%m-%d"))
            cur += dt.timedelta(days=1)
        if s_dt.hour == 0 and s_dt.minute < 10:
            candidate_days.add((s_dt - dt.timedelta(days=1)).strftime("%Y-%m-%d"))

    overlapping: list[AudioChunk] = []
    for d in sorted(candidate_days):
        day_dir = CHUNKS_ROOT / d
        if not day_dir.exists():
            continue
        for p in sorted(day_dir.glob("*.aac")):
            c = parse_chunk(p)
            if c and not c.is_memo and meeting.overlaps_range(c.start_epoch, c.end_epoch, pad_s=0.5):
                overlapping.append(c)
    overlapping.sort(key=lambda c: c.start_epoch)
    return overlapping


def _merge_padded_windows(segments: list[tuple[float, float]], pad_s: float) -> list[tuple[float, float]]:
    if not segments:
        return []
    raw = sorted((s - pad_s, e + pad_s) for s, e in segments)
    merged: list[tuple[float, float]] = [raw[0]]
    for s, e in raw[1:]:
        prev_s, prev_e = merged[-1]
        if s <= prev_e:
            merged[-1] = (prev_s, max(prev_e, e))
        else:
            merged.append((s, e))
    return merged


def extract_meeting_audio_lossless(
    meeting: MeetingMarker,
    overlapping_chunks: list[AudioChunk],
    out_path: Path,
    pad_s: float = 0.5,
) -> tuple[float, list[tuple[float, float, float]], str]:
    """Losslessly slices ADTS frames falling inside any active segment of `meeting`
    (skipping paused breaks even within a single 5-min chunk) into one standalone `.aac` file.
    Returns `(extracted_duration_s, offset_map, content_sig)`.
    """
    windows = _merge_padded_windows(meeting.segments, pad_s=pad_s)
    extracted_buf = bytearray()
    offset_map: list[tuple[float, float, float]] = []
    cursor_s = 0.0
    sig_parts: list[str] = [
        ",".join(f"{int(s * 1000)}-{int(e * 1000)}" for s, e in meeting.segments)
    ]

    def _in_any_window(f_start: float, f_end: float) -> bool:
        for ws, we in windows:
            if f_end >= ws and f_start <= we:
                return True
        return False

    for ch in overlapping_chunks:
        raw = ch.path.read_bytes()
        frames = iter_adts_frames(raw)
        if not frames:
            continue
        chunk_t = ch.start_epoch
        run_wall_start: float | None = None
        run_dur_s = 0.0
        chunk_kept_bytes = 0

        for off, flen, fdur in frames:
            f_start = chunk_t
            f_end = chunk_t + fdur
            chunk_t = f_end
            if _in_any_window(f_start, f_end):
                if run_wall_start is None:
                    run_wall_start = f_start
                extracted_buf.extend(raw[off:off + flen])
                run_dur_s += fdur
                chunk_kept_bytes += flen
            else:
                if run_wall_start is not None and run_dur_s > 0:
                    offset_map.append((cursor_s, cursor_s + run_dur_s, run_wall_start))
                    cursor_s += run_dur_s
                    run_wall_start = None
                    run_dur_s = 0.0

        if run_wall_start is not None and run_dur_s > 0:
            offset_map.append((cursor_s, cursor_s + run_dur_s, run_wall_start))
            cursor_s += run_dur_s
        if chunk_kept_bytes > 0:
            sig_parts.append(f"{ch.path.name}:{ch.size_bytes}:{chunk_kept_bytes}")

    if cursor_s <= 0 or not extracted_buf:
        return 0.0, [], ""

    sig = hashlib.sha1("|".join(sig_parts).encode("utf-8")).hexdigest()[:12]
    out_path.parent.mkdir(parents=True, exist_ok=True)
    if not (out_path.exists() and out_path.stat().st_size == len(extracted_buf)):
        tmp = out_path.with_suffix(".aac.tmp")
        tmp.write_bytes(bytes(extracted_buf))
        shutil.move(str(tmp), str(out_path))
    return cursor_s, offset_map, sig


# --- Stage 2 & 3: Pluggable ASR Backends (None / Doubao / OpenAI Whisper) --

def _load_glossary(path: Path | None) -> list[tuple[str, str]]:
    if path is None or not path.exists():
        return []
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
        pairs = data.get("replacements") or []
        return [(str(a), str(b)) for a, b in pairs if a and b]
    except Exception:
        return []


def _apply_glossary(text: str, glossary: list[tuple[str, str]]) -> str:
    for src, dst in glossary:
        if src in text:
            text = text.replace(src, dst)
    return text


def _post_json(url: str, headers: dict[str, str], body: dict, timeout: int = 180) -> tuple[int, dict[str, str], str]:
    payload = json.dumps(body, ensure_ascii=False).encode("utf-8")
    req = urllib.request.Request(url, data=payload, headers=headers, method="POST")
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            resp_headers = {k.lower(): v for k, v in resp.headers.items()}
            return resp.status, resp_headers, resp.read().decode("utf-8", errors="replace")
    except urllib.error.HTTPError as e:
        resp_headers = {k.lower(): v for k, v in e.headers.items()}
        return e.code, resp_headers, e.read().decode("utf-8", errors="replace")


def _encode_asr_mp3_bytes(audio_path: Path, ss: float | None = None, dur: float | None = None) -> bytes:
    """Non-destructive in-memory loudness leveling before ASR upload (never modifies audio on disk)."""
    asr_filter = "highpass=f=90,dynaudnorm=f=250:g=11:p=0.88:m=8.0:t=0.006,alimiter=limit=0.92"
    cmd = [FFMPEG_BIN, "-v", "error"]
    if ss is not None and ss > 0:
        cmd += ["-ss", f"{ss:.3f}"]
    cmd += ["-i", str(audio_path)]
    if dur is not None and dur > 0:
        cmd += ["-t", f"{dur:.3f}"]
    cmd += ["-af", asr_filter, "-ac", "1", "-ar", "16000", "-b:a", "24k", "-f", "mp3", "pipe:1"]
    proc = subprocess.run(cmd, capture_output=True, check=False)
    if proc.returncode != 0 or not proc.stdout:
        raise RuntimeError(f"ffmpeg 转码失败 ({audio_path.name}): {proc.stderr.decode('utf-8', 'replace').strip()}")
    return proc.stdout


def _compact_with_vad_helper(audio_path: Path, tmp_mp3: Path) -> dict | None:
    if not (VAD_VENV_PYTHON.exists() and VAD_COMPACT_SCRIPT.exists()):
        return None
    try:
        proc = subprocess.run(
            [str(VAD_VENV_PYTHON), str(VAD_COMPACT_SCRIPT), str(audio_path), str(tmp_mp3)],
            capture_output=True,
            text=True,
            timeout=180,
            check=False,
        )
        if proc.returncode != 0 or not proc.stdout.strip():
            print(
                f"[vad-compact] 降级直传（VAD 异常 rc={proc.returncode}）: {proc.stderr.strip()[:200]}",
                flush=True,
            )
            return None
        return json.loads(proc.stdout.strip())
    except Exception as e:
        print(f"[vad-compact] 降级直传（异常：{e}）", flush=True)
        return None


def _map_compact_to_orig(t_s: float, segments: list[list[float]]) -> float:
    """Maps a timestamp in compacted MP3 back to exact original stitched-audio offset."""
    if not segments:
        return t_s
    for c_start, c_end, o_start, o_end in segments:
        if t_s <= c_end + 1e-3:
            offset = max(0.0, t_s - c_start)
            return min(o_end, o_start + offset)
    c_start, c_end, o_start, o_end = segments[-1]
    return min(o_end, o_start + max(0.0, t_s - c_start))


class NullASREngine:
    """Archive-only no-op ASR engine (`OPENBEE_ASR_PROVIDER=none`)."""

    provider_name = "none"
    cache_prefix = "none"
    enabled = False

    def transcribe_audio_file(
        self,
        audio_path: Path,
        cache_key: str,
        duration_s: float,
        enable_vad_compact: bool = False,
    ) -> list[dict]:
        return []


class OpenAIWhisperASREngine:
    """OpenAI-compatible `/audio/transcriptions` ASR engine (OpenAI, Groq, local Whisper servers)."""

    provider_name = "openai-whisper"
    cache_prefix = "whisper1"
    enabled = True
    WINDOW_MAX_SECONDS = 3600.0  # 24kbps mono MP3 -> ~10.8 MB/hour, safely under 25MB limit

    def __init__(self) -> None:
        self._base_url = WHISPER_BASE_URL
        self._api_key = WHISPER_API_KEY
        self._model = WHISPER_MODEL
        self._language = WHISPER_LANGUAGE
        self._glossary = _load_glossary(GLOSSARY_PATH)
        if not self._api_key and "api.openai.com" in self._base_url:
            raise RuntimeError("未找到 OPENBEE_WHISPER_API_KEY / OPENAI_API_KEY，请在 .env 中配置")

    def _upload_multipart(self, mp3_bytes: bytes, filename: str) -> dict:
        boundary = f"----OpenBeeBoundary{uuid.uuid4().hex}"
        parts: list[bytes] = []

        def _add_field(name: str, value: str) -> None:
            parts.append(
                f"--{boundary}\r\n"
                f'Content-Disposition: form-data; name="{name}"\r\n\r\n'
                f"{value}\r\n".encode("utf-8")
            )

        _add_field("model", self._model)
        _add_field("response_format", "verbose_json")
        if self._language:
            _add_field("language", self._language)

        parts.append(
            f"--{boundary}\r\n"
            f'Content-Disposition: form-data; name="file"; filename="{filename}"\r\n'
            f"Content-Type: audio/mpeg\r\n\r\n".encode("utf-8")
        )
        parts.append(mp3_bytes)
        parts.append(f"\r\n--{boundary}--\r\n".encode("utf-8"))
        body = b"".join(parts)

        headers = {
            "Content-Type": f"multipart/form-data; boundary={boundary}",
        }
        if self._api_key:
            headers["Authorization"] = f"Bearer {self._api_key}"

        url = f"{self._base_url}/audio/transcriptions"
        req = urllib.request.Request(url, data=body, headers=headers, method="POST")
        try:
            with urllib.request.urlopen(req, timeout=300) as resp:
                raw_txt = resp.read().decode("utf-8", errors="replace")
                return json.loads(raw_txt) if raw_txt.strip() else {}
        except urllib.error.HTTPError as e:
            err_txt = e.read().decode("utf-8", errors="replace")
            raise RuntimeError(f"Whisper ASR 失败: http={e.code} body={err_txt[:300]}")

    def _extract_sentences(self, raw: dict, time_offset_s: float = 0.0) -> list[dict]:
        out: list[dict] = []
        segments = raw.get("segments") if isinstance(raw, dict) else None
        if isinstance(segments, list):
            for seg in segments:
                if not isinstance(seg, dict):
                    continue
                txt = _apply_glossary(str(seg.get("text") or "").strip(), self._glossary)
                if not txt:
                    continue
                s0 = float(seg.get("start") or 0.0)
                s1 = float(seg.get("end") or s0)
                out.append({
                    "rel_start": round(time_offset_s + s0, 3),
                    "rel_end": round(time_offset_s + s1, 3),
                    "text": txt,
                    "speaker": "",
                })
        if not out and isinstance(raw, dict):
            full_txt = _apply_glossary(str(raw.get("text") or "").strip(), self._glossary)
            if full_txt:
                out.append({
                    "rel_start": round(time_offset_s, 3),
                    "rel_end": round(time_offset_s, 3),
                    "text": full_txt,
                    "speaker": "",
                })
        return out

    def transcribe_audio_file(
        self,
        audio_path: Path,
        cache_key: str,
        duration_s: float,
        enable_vad_compact: bool = False,
    ) -> list[dict]:
        CACHE_ROOT.mkdir(parents=True, exist_ok=True)
        cache_path = CACHE_ROOT / f"{self.cache_prefix}_{cache_key}.json"
        if cache_path.exists():
            try:
                return json.loads(cache_path.read_text(encoding="utf-8"))
            except Exception:
                pass

        t0 = time.monotonic()
        sentences: list[dict] = []
        vad_info: dict | None = None
        tmp_vad_mp3 = CACHE_ROOT / f".vad_tmp_{uuid.uuid4().hex[:10]}.mp3"

        try:
            if enable_vad_compact and duration_s >= VAD_MIN_SESSION_SECONDS:
                vad_info = _compact_with_vad_helper(audio_path, tmp_vad_mp3)

            if vad_info and vad_info.get("compacted"):
                if vad_info.get("empty"):
                    cache_path.write_text("[]", encoding="utf-8")
                    return []
                kept_dur = float(vad_info["kept_dur"])
                seg_map = vad_info["segments"]
                compact_sents: list[dict] = []
                offset = 0.0
                while offset < kept_dur:
                    win_dur = min(self.WINDOW_MAX_SECONDS, kept_dur - offset)
                    mp3_bytes = (
                        tmp_vad_mp3.read_bytes()
                        if offset == 0.0 and kept_dur <= self.WINDOW_MAX_SECONDS
                        else _encode_asr_mp3_bytes(tmp_vad_mp3, ss=offset, dur=win_dur)
                    )
                    raw = self._upload_multipart(mp3_bytes, f"{audio_path.stem}.mp3")
                    compact_sents.extend(self._extract_sentences(raw, time_offset_s=offset))
                    offset += win_dur

                for s in compact_sents:
                    orig_start = _map_compact_to_orig(s["rel_start"], seg_map)
                    orig_end = max(orig_start, _map_compact_to_orig(s["rel_end"], seg_map))
                    sentences.append({
                        "rel_start": round(orig_start, 3),
                        "rel_end": round(orig_end, 3),
                        "text": s["text"],
                        "speaker": "",
                    })
            else:
                offset = 0.0
                while offset < max(duration_s, 0.1):
                    win_dur = min(self.WINDOW_MAX_SECONDS, max(duration_s - offset, 0.1))
                    mp3_bytes = (
                        _encode_asr_mp3_bytes(audio_path)
                        if offset == 0.0 and duration_s <= self.WINDOW_MAX_SECONDS
                        else _encode_asr_mp3_bytes(audio_path, ss=offset, dur=win_dur)
                    )
                    raw = self._upload_multipart(mp3_bytes, f"{audio_path.stem}.mp3")
                    sentences.extend(self._extract_sentences(raw, time_offset_s=offset))
                    if duration_s <= self.WINDOW_MAX_SECONDS:
                        break
                    offset += win_dur
        finally:
            tmp_vad_mp3.unlink(missing_ok=True)

        cache_path.write_text(json.dumps(sentences, ensure_ascii=False, indent=2), encoding="utf-8")
        cost = time.monotonic() - t0
        print(
            f"[whisper-asr] 转写完成 {audio_path.name} ({format_duration(duration_s)}) -> {len(sentences)} 句 ({cost:.1f}s)",
            flush=True,
        )
        return sentences


class DoubaoSeedASREngine:
    """Volcengine Doubao Seed-ASR 2.0 (`volc.seedasr.auc`) direct-upload engine."""

    provider_name = "doubao-seedasr-2.0"
    cache_prefix = "doubao2"
    enabled = True
    FLASH_MAX_SECONDS = 300.0       # <= 5 min: sync Flash API (1-4s turnaround)
    WINDOW_MAX_SECONDS = 18000.0    # <= 5 hours: single whole-session submit (consistent speakers)

    def __init__(self, use_speaker: bool = True, env_path: Path = VOLC_ENV_PATH) -> None:
        self._use_speaker = use_speaker
        file_env = _load_env_file(env_path)
        self._api_key = os.environ.get("VOLC_API_KEY") or file_env.get("VOLC_API_KEY") or ""
        self._resource_id = os.environ.get("VOLC_RESOURCE_ID") or file_env.get("VOLC_RESOURCE_ID") or "volc.seedasr.auc"
        if not self._api_key:
            raise RuntimeError(f"未找到 VOLC_API_KEY，请在 .env 或 {env_path} 中配置")
        self._glossary = _load_glossary(GLOSSARY_PATH)

    def _encode_mp3_bytes(self, audio_path: Path, ss: float | None = None, dur: float | None = None) -> bytes:
        return _encode_asr_mp3_bytes(audio_path, ss=ss, dur=dur)

    def _request_body(self, mp3_bytes: bytes) -> dict:
        return {
            "user": {"uid": "open-bee-client"},
            "audio": {
                "data": base64.b64encode(mp3_bytes).decode("ascii"),
                "format": "mp3",
            },
            "request": {
                "model_name": "bigmodel",
                "enable_itn": True,
                "enable_punc": True,
                "enable_ddc": True,
                "enable_speaker_info": self._use_speaker,
                "show_utterances": True,
            },
        }

    def _transcribe_mp3_window(self, mp3_bytes: bytes, window_dur_s: float) -> dict:
        req_id = str(uuid.uuid4())
        headers = {
            "Content-Type": "application/json",
            "x-api-key": self._api_key,
            "X-Api-Resource-Id": self._resource_id,
            "X-Api-Request-Id": req_id,
            "X-Api-Sequence": "-1",
        }
        body = self._request_body(mp3_bytes)

        # Short audio (<= 5 min): synchronous Flash endpoint (instant return)
        if window_dur_s <= self.FLASH_MAX_SECONDS:
            http_code, resp_headers, text = _post_json(DOUBAO_FLASH_URL, headers, body, timeout=120)
            sc = resp_headers.get("x-api-status-code", "")
            if http_code == 200 and sc == "20000000":
                return json.loads(text) if text.strip() else {}
            if http_code == 200 and sc == "20000003":
                print("[doubao-asr] 静音无人声 (flash status=20000003)，视为空转写", flush=True)
                return {}
            # Fall through to async submit/query if flash rejects or times out

        # Async submit + query (handles up to 90-min audio rock-solidly)
        req_id = str(uuid.uuid4())
        headers["X-Api-Request-Id"] = req_id
        http_code, resp_headers, text = _post_json(DOUBAO_SUBMIT_URL, headers, body, timeout=180)
        sc = resp_headers.get("x-api-status-code", "")
        msg = resp_headers.get("x-api-message", "")
        if http_code != 200 or (sc and sc != "20000000"):
            raise RuntimeError(f"豆包 ASR 提交失败: http={http_code} status={sc} msg={msg} body={text[:300]}")

        q_headers = {
            "Content-Type": "application/json",
            "x-api-key": self._api_key,
            "X-Api-Resource-Id": self._resource_id,
            "X-Api-Request-Id": req_id,
        }
        t0 = time.monotonic()
        while True:
            time.sleep(3.0)
            q_http, q_hdr, q_text = _post_json(DOUBAO_QUERY_URL, q_headers, {}, timeout=60)
            q_sc = q_hdr.get("x-api-status-code", "")
            q_msg = q_hdr.get("x-api-message", "")
            if q_sc == "20000000":
                return json.loads(q_text) if q_text.strip() else {}
            if q_sc == "20000003":
                print("[doubao-asr] 静音无人声 (status=20000003)，视为空转写", flush=True)
                return {}
            if q_sc in ("20000001", "20000002"):
                if time.monotonic() - t0 > 900.0:
                    raise TimeoutError(f"豆包 ASR 查询超时 (req_id={req_id})")
                continue
            raise RuntimeError(f"豆包 ASR 查询失败: http={q_http} status={q_sc} msg={q_msg} body={q_text[:300]}")

    def _extract_sentences(self, raw: dict, time_offset_s: float = 0.0) -> list[dict]:
        result = raw.get("result") if isinstance(raw, dict) else None
        if not isinstance(result, dict):
            return []
        utterances = result.get("utterances") or []
        speaker_map: dict[str, str] = {}
        out: list[dict] = []

        for u in utterances:
            if not isinstance(u, dict):
                continue
            txt = _apply_glossary(str(u.get("text") or "").strip(), self._glossary)
            if not txt:
                continue
            start_ms = int(u.get("start_time") or 0)
            end_ms = int(u.get("end_time") or start_ms)
            add = u.get("additions") if isinstance(u.get("additions"), dict) else {}
            raw_spk = u.get("speaker") if u.get("speaker") is not None else add.get("speaker")
            spk_label = ""
            if self._use_speaker and raw_spk is not None and str(raw_spk).strip() != "":
                key = str(raw_spk).strip()
                if key not in speaker_map:
                    speaker_map[key] = f"S{len(speaker_map) + 1}"
                spk_label = speaker_map[key]
            out.append({
                "rel_start": round(time_offset_s + start_ms / 1000.0, 3),
                "rel_end": round(time_offset_s + end_ms / 1000.0, 3),
                "text": txt,
                "speaker": spk_label,
            })

        if not out:
            full_text = _apply_glossary(str(result.get("text") or "").strip(), self._glossary)
            if full_text:
                out.append({
                    "rel_start": round(time_offset_s, 3),
                    "rel_end": round(time_offset_s, 3),
                    "text": full_text,
                    "speaker": "",
                })
        return out

    def _compact_with_vad(self, audio_path: Path, tmp_mp3: Path) -> dict | None:
        return _compact_with_vad_helper(audio_path, tmp_mp3)

    @staticmethod
    def _map_compact_to_orig(t_s: float, segments: list[list[float]]) -> float:
        return _map_compact_to_orig(t_s, segments)

    def transcribe_audio_file(
        self,
        audio_path: Path,
        cache_key: str,
        duration_s: float,
        enable_vad_compact: bool = False,
    ) -> list[dict]:
        """Transcribes a complete audio file (stitched session or voice memo) once via Doubao Seed-ASR 2.0, cached."""
        CACHE_ROOT.mkdir(parents=True, exist_ok=True)
        cache_path = CACHE_ROOT / f"doubao2_{cache_key}.json"
        if cache_path.exists():
            try:
                return json.loads(cache_path.read_text(encoding="utf-8"))
            except Exception:
                pass

        t0 = time.monotonic()
        sentences: list[dict] = []
        vad_info: dict | None = None
        tmp_vad_mp3 = CACHE_ROOT / f".vad_tmp_{uuid.uuid4().hex[:10]}.mp3"

        try:
            if enable_vad_compact and duration_s >= VAD_MIN_SESSION_SECONDS:
                vad_info = self._compact_with_vad(audio_path, tmp_vad_mp3)

            if vad_info and vad_info.get("compacted"):
                if vad_info.get("empty"):
                    cache_path.write_text("[]", encoding="utf-8")
                    print(
                        f"[vad-compact] {audio_path.name} ({format_duration(duration_s)}) 无人声，跳过豆包 ASR（省 100%，耗时 {vad_info.get('elapsed_s', 0)}s）",
                        flush=True,
                    )
                    return []

                kept_dur = float(vad_info["kept_dur"])
                saved_pct = float(vad_info.get("saved_pct", 0.0))
                seg_map = vad_info["segments"]
                print(
                    f"[vad-compact] {audio_path.name} 静音压缩：{format_duration(duration_s)} → {format_duration(kept_dur)}（省 {saved_pct:.1f}%，VAD {vad_info.get('elapsed_s', 0)}s）",
                    flush=True,
                )

                if kept_dur <= self.WINDOW_MAX_SECONDS:
                    mp3_bytes = tmp_vad_mp3.read_bytes()
                    raw = self._transcribe_mp3_window(mp3_bytes, kept_dur)
                    compact_sents = self._extract_sentences(raw, time_offset_s=0.0)
                else:
                    compact_sents = []
                    offset = 0.0
                    while offset < kept_dur:
                        win_dur = min(self.WINDOW_MAX_SECONDS, kept_dur - offset)
                        mp3_bytes = self._encode_mp3_bytes(tmp_vad_mp3, ss=offset, dur=win_dur)
                        raw = self._transcribe_mp3_window(mp3_bytes, win_dur)
                        compact_sents.extend(self._extract_sentences(raw, time_offset_s=offset))
                        offset += win_dur

                for s in compact_sents:
                    orig_start = self._map_compact_to_orig(s["rel_start"], seg_map)
                    orig_end = max(orig_start, self._map_compact_to_orig(s["rel_end"], seg_map))
                    sentences.append({
                        "rel_start": round(orig_start, 3),
                        "rel_end": round(orig_end, 3),
                        "text": s["text"],
                        "speaker": s.get("speaker", ""),
                    })
            else:
                if duration_s <= self.WINDOW_MAX_SECONDS:
                    mp3_bytes = self._encode_mp3_bytes(audio_path)
                    raw = self._transcribe_mp3_window(mp3_bytes, duration_s)
                    sentences = self._extract_sentences(raw, time_offset_s=0.0)
                else:
                    offset = 0.0
                    while offset < duration_s:
                        win_dur = min(self.WINDOW_MAX_SECONDS, duration_s - offset)
                        mp3_bytes = self._encode_mp3_bytes(audio_path, ss=offset, dur=win_dur)
                        raw = self._transcribe_mp3_window(mp3_bytes, win_dur)
                        sentences.extend(self._extract_sentences(raw, time_offset_s=offset))
                        offset += win_dur
        finally:
            tmp_vad_mp3.unlink(missing_ok=True)

        cache_path.write_text(json.dumps(sentences, ensure_ascii=False, indent=2), encoding="utf-8")
        cost = time.monotonic() - t0
        print(
            f"[doubao-asr] 整场转写完成 {audio_path.name} ({format_duration(duration_s)}) -> {len(sentences)} 句 ({cost:.1f}s)",
            flush=True,
        )
        return sentences


def build_asr_engine(provider: str, use_speaker: bool = True):
    p = (provider or "none").strip().lower()
    if p in ("none", "off", "disabled", "archive"):
        return NullASREngine()
    if p in ("doubao", "volc", "volcengine"):
        return DoubaoSeedASREngine(use_speaker=use_speaker)
    if p in ("openai_whisper", "whisper", "openai"):
        return OpenAIWhisperASREngine()
    raise ValueError(f"不支持的 ASR provider: {provider}（可选：none / doubao / openai_whisper）")


def _asr_cache_prefix(provider: str) -> str:
    p = (provider or "none").strip().lower()
    if p in ("doubao", "volc", "volcengine"):
        return "doubao2"
    if p in ("openai_whisper", "whisper", "openai"):
        return "whisper1"
    return "none"


# --- Stage 3: Stitch FIRST -> Offset Map -> Transcribe Whole Session --------

def ensure_chunk_vad_cache(chunks: list[AudioChunk]) -> dict[str, dict]:
    """Reads cached per-chunk Silero VAD sustained speech spans, batch-scanning only uncached chunks."""
    if not chunks or not (VAD_VENV_PYTHON.exists() and VAD_COMPACT_SCRIPT.exists()):
        return {}
    VAD_CACHE_ROOT.mkdir(parents=True, exist_ok=True)
    result: dict[str, dict] = {}
    missing: list[str] = []
    for c in chunks:
        cfile = VAD_CACHE_ROOT / f"{c.path.stem}_{c.size_bytes}.json"
        if cfile.exists():
            try:
                result[str(c.path)] = json.loads(cfile.read_text(encoding="utf-8"))
                continue
            except Exception:
                pass
        missing.append(str(c.path))

    if missing:
        try:
            proc = subprocess.run(
                [str(VAD_VENV_PYTHON), str(VAD_COMPACT_SCRIPT), "--scan-chunks", str(VAD_CACHE_ROOT)],
                input=json.dumps(missing),
                capture_output=True,
                text=True,
                timeout=max(60, len(missing) * 5),
                check=False,
            )
            if proc.returncode == 0 and proc.stdout.strip():
                scanned = json.loads(proc.stdout.strip())
                result.update(scanned)
        except Exception as e:
            print(f"[vad-split] 分片人声扫描失败，降级按时间间隔分场: {e}", flush=True)
    return result


def stitch_sessions(
    chunks: list[AudioChunk],
    max_gap_s: float = SESSION_GAP_SECONDS,
    use_vad_split: bool = True,
) -> list[list[AudioChunk]]:
    if not chunks:
        return []
    ordered = sorted(chunks, key=lambda c: c.start_epoch)

    # Smart VAD splitting (effective from VAD_SPLIT_EFFECTIVE_DATE onwards so old already-finished
    # historical days don't spuriously invalidate their existing cache keys).
    can_vad = (
        use_vad_split
        and ordered[0].date_str >= VAD_SPLIT_EFFECTIVE_DATE
        and VAD_VENV_PYTHON.exists()
        and VAD_COMPACT_SCRIPT.exists()
    )
    if can_vad:
        vad_map = ensure_chunk_vad_cache(ordered)
        if vad_map:
            sessions: list[list[AudioChunk]] = []
            cur: list[AudioChunk] = []
            last_speech_ep: float | None = None
            for ch in ordered:
                entry = vad_map.get(str(ch.path))
                spans = (entry or {}).get("sustained_spans") or []
                if not spans:
                    # Pure-silence chunk between conversations: skip so it never glues sessions together
                    continue
                first_ep = ch.start_epoch + float(spans[0][0])
                last_ep = ch.start_epoch + float(spans[-1][1])
                if cur and last_speech_ep is not None:
                    speech_gap = first_ep - last_speech_ep
                    span_dur = ch.end_epoch - cur[0].start_epoch
                    if speech_gap > SPEECH_GAP_SPLIT_SECONDS or span_dur >= MAX_SESSION_SPAN_SECONDS:
                        sessions.append(cur)
                        cur = [ch]
                    else:
                        cur.append(ch)
                else:
                    cur = [ch]
                last_speech_ep = last_ep
            if cur:
                sessions.append(cur)
            return sessions

    enforce_max_span = ordered[0].date_str >= VAD_SPLIT_EFFECTIVE_DATE
    sessions = [[ordered[0]]]
    for ch in ordered[1:]:
        prev = sessions[-1][-1]
        gap = ch.start_epoch - prev.end_epoch
        span_dur = ch.end_epoch - sessions[-1][0].start_epoch
        if gap <= max_gap_s and (not enforce_max_span or span_dur < MAX_SESSION_SPAN_SECONDS):
            sessions[-1].append(ch)
        else:
            sessions.append([ch])
    return sessions


def concatenate_adts_lossless(chunks: list[AudioChunk], out_path: Path) -> None:
    out_path.parent.mkdir(parents=True, exist_ok=True)
    expected_size = sum(c.size_bytes for c in chunks)
    if out_path.exists() and out_path.stat().st_size == expected_size:
        return
    tmp = out_path.with_suffix(".aac.tmp")
    with tmp.open("wb") as out_f:
        for ch in chunks:
            out_f.write(ch.path.read_bytes())
    shutil.move(str(tmp), str(out_path))


def build_offset_map(chunks: list[AudioChunk]) -> list[tuple[float, float, float]]:
    """Returns [(concat_start_s, concat_end_s, chunk_wall_start_epoch), ...]."""
    mapping: list[tuple[float, float, float]] = []
    cursor = 0.0
    for ch in chunks:
        mapping.append((cursor, cursor + ch.duration_s, ch.start_epoch))
        cursor += ch.duration_s
    return mapping


def map_concat_offset_to_wall_epoch(offset_s: float, offset_map: list[tuple[float, float, float]]) -> float:
    """Maps a timestamp inside the concatenated audio back to exact real wall-clock epoch."""
    if not offset_map:
        return 0.0
    for c_start, c_end, wall_start in offset_map:
        if offset_s <= c_end + 1e-3:
            return wall_start + max(0.0, offset_s - c_start)
    last_start, last_end, last_wall = offset_map[-1]
    return last_wall + max(0.0, offset_s - last_start)


def session_cache_key(stamp: str, chunks: list[AudioChunk]) -> str:
    sig = "|".join(f"{c.path.name}:{c.size_bytes}" for c in chunks)
    digest = hashlib.sha1(sig.encode("utf-8")).hexdigest()[:12]
    return f"session_{stamp}_{digest}"


def merge_timeline_paragraphs(
    timeline: list[tuple[float, int, object]],
    merge_gap_s: float = 2.5,
    max_chars: int = 320,
) -> list[tuple[float, int, object]]:
    """Merges consecutive same-speaker utterances (gap <= 2.5s, <= 320 chars) without crossing bookmarks."""
    merged: list[tuple[float, int, object]] = []
    for ts_ep, kind, obj in timeline:
        if kind == 0 and merged and merged[-1][1] == 0:
            prev_u = merged[-1][2]
            curr_u = obj
            if (
                isinstance(prev_u, Utterance)
                and isinstance(curr_u, Utterance)
                and prev_u.speaker == curr_u.speaker
                and (curr_u.abs_start - prev_u.abs_end) <= merge_gap_s
                and (len(prev_u.text) + len(curr_u.text)) <= max_chars
            ):
                merged[-1] = (
                    merged[-1][0],
                    0,
                    Utterance(
                        abs_start=prev_u.abs_start,
                        abs_end=max(prev_u.abs_end, curr_u.abs_end),
                        text=prev_u.text + curr_u.text,
                        speaker=prev_u.speaker,
                    ),
                )
                continue
        merged.append((ts_ep, kind, obj))
    return merged


# --- Stage 4: Pluggable LLM Minutes & Title Generators (OpenAI / Agy) -------

MINUTES_JSON_SCHEMA = json.dumps({
    "type": "object",
    "properties": {
        "title": {
            "type": "string",
            "description": "8到16字精炼中文主题标题，直击核心讨论对象，不含日期时间、书名号、引号或斜杠",
        },
        "keywords": {
            "type": "array",
            "items": {"type": "string"},
            "description": "3到6个核心关键词",
        },
        "minutes_markdown": {
            "type": "string",
            "description": "高信噪比中文Markdown纪要正文（从 ## 一句话概览 开始，不要重复写一级标题或YAML）",
        },
    },
    "required": ["title", "keywords", "minutes_markdown"],
}, ensure_ascii=False)

_FALLBACK_MINUTES_PROMPT = """你是一位高信噪比的会议与对话纪要整理助手。请将下面的语音逐字稿整理为 JSON 对象，严格包含三个键：`title`（8-16字主题标题）、`keywords`（3-6个关键词数组）、`minutes_markdown`（从 `## 一句话概览` 开始的 Markdown 正文，保留 `[HH:MM:SS]` 时间戳）。

- 日期：{date_str}
- 时间：{start_time_str} – {end_time_str}（时长 {duration_str}）
- 重点标记数：{bookmarks_count}

**完整逐字稿**：
{transcript_body}
"""


def render_minutes_prompt(
    *,
    date_str: str,
    start_time_str: str,
    end_time_str: str,
    duration_str: str,
    transcript_body: str,
    bookmarks_count: int,
) -> str:
    body_for_prompt = transcript_body
    if len(body_for_prompt) > 65000:
        body_for_prompt = body_for_prompt[:50000] + "\n\n...（中段过长已省略）...\n\n" + body_for_prompt[-14000:]

    template = _FALLBACK_MINUTES_PROMPT
    if PROMPT_PATH.exists():
        try:
            loaded = PROMPT_PATH.read_text(encoding="utf-8").strip()
            if loaded:
                template = loaded
        except Exception:
            pass

    return template.format(
        date_str=date_str,
        start_time_str=start_time_str,
        end_time_str=end_time_str,
        duration_str=duration_str,
        bookmarks_count=bookmarks_count,
        transcript_body=body_for_prompt,
    )


def _parse_json_object_loose(raw_text: str) -> dict:
    txt = raw_text.strip()
    if txt.startswith("```"):
        txt = re.sub(r"^```(?:json)?\s*", "", txt)
        txt = re.sub(r"\s*```$", "", txt).strip()
    try:
        parsed = json.loads(txt)
        if isinstance(parsed, dict):
            return parsed
    except json.JSONDecodeError:
        pass
    lo = txt.find("{")
    hi = txt.rfind("}")
    if lo >= 0 and hi > lo:
        parsed = json.loads(txt[lo : hi + 1])
        if isinstance(parsed, dict):
            return parsed
    raise RuntimeError(f"LLM 输出不是合法 JSON 对象: head={raw_text[:240]}")


def sanitize_filename_title(title: str) -> str:
    cleaned = re.sub(r'[\\/:*?"<>|\r\n\t#\[\]`《》「」【】“”‘’]+', "", title or "").strip()
    cleaned = re.sub(r"\s+", "-", cleaned)
    cleaned = cleaned.strip("-_ .。")
    if len(cleaned) > 24:
        cleaned = cleaned[:24].rstrip("-_ ")
    return cleaned or "对话"


class OpenAIMinutesEngine:
    """Generates session minutes + title via any OpenAI-compatible `/chat/completions` API."""

    provider_name = "openai"
    cache_prefix = "openai_v1"

    def __init__(
        self,
        model: str = DEFAULT_LLM_MODEL,
        base_url: str = LLM_BASE_URL,
        api_key: str = LLM_API_KEY,
    ) -> None:
        self._model = model or DEFAULT_LLM_MODEL
        self._base_url = (base_url or LLM_BASE_URL).rstrip("/")
        self._api_key = api_key if api_key is not None else LLM_API_KEY
        if not self._api_key and "api.openai.com" in self._base_url:
            raise RuntimeError("未找到 OPENBEE_LLM_API_KEY / OPENAI_API_KEY，请在 .env 中配置")

    def generate_minutes(
        self,
        cache_key: str,
        date_str: str,
        start_time_str: str,
        end_time_str: str,
        duration_str: str,
        transcript_body: str,
        bookmarks_count: int,
    ) -> dict:
        MINUTES_CACHE_ROOT.mkdir(parents=True, exist_ok=True)
        cache_path = MINUTES_CACHE_ROOT / f"{self.cache_prefix}_{cache_key}.json"
        if cache_path.exists():
            try:
                cached = json.loads(cache_path.read_text(encoding="utf-8"))
                if cached.get("title") and cached.get("minutes_markdown"):
                    return cached
            except Exception:
                pass

        prompt = render_minutes_prompt(
            date_str=date_str,
            start_time_str=start_time_str,
            end_time_str=end_time_str,
            duration_str=duration_str,
            transcript_body=transcript_body,
            bookmarks_count=bookmarks_count,
        )

        headers = {"Content-Type": "application/json"}
        if self._api_key:
            headers["Authorization"] = f"Bearer {self._api_key}"

        url = f"{self._base_url}/chat/completions"
        body: dict = {
            "model": self._model,
            "temperature": 0.2,
            "response_format": {"type": "json_object"},
            "messages": [
                {"role": "system", "content": "Always respond with a single valid JSON object."},
                {"role": "user", "content": prompt},
            ],
        }

        t0 = time.monotonic()
        http_code, _, resp_text = _post_json(url, headers, body, timeout=180)
        if http_code == 400 and "response_format" in resp_text:
            # Some OpenAI-compatible servers (e.g. older Ollama/vLLM models) reject response_format
            body.pop("response_format", None)
            http_code, _, resp_text = _post_json(url, headers, body, timeout=180)
        if http_code != 200:
            raise RuntimeError(f"OpenAI 兼容纪要接口失败 (http={http_code}): {resp_text[:300]}")

        wrapper = json.loads(resp_text)
        choices = wrapper.get("choices") or []
        if not choices:
            raise RuntimeError(f"LLM 返回空 choices: {resp_text[:240]}")
        content = str((choices[0].get("message") or {}).get("content") or "").strip()
        structured = _parse_json_object_loose(content)

        title = sanitize_filename_title(str(structured.get("title") or ""))
        keywords = [str(k).strip() for k in (structured.get("keywords") or []) if str(k).strip()][:8]
        minutes_md = str(structured.get("minutes_markdown") or "").strip()
        if not minutes_md:
            raise RuntimeError("LLM 返回空的 minutes_markdown")

        result = {
            "title": title,
            "keywords": keywords,
            "minutes_markdown": minutes_md,
            "model": f"openai/{self._model}",
        }
        cache_path.write_text(json.dumps(result, ensure_ascii=False, indent=2), encoding="utf-8")
        cost = time.monotonic() - t0
        print(f"[llm-minutes] 纪要生成完成 -> 「{title}」 ({cost:.1f}s)", flush=True)
        return result


class AgyMinutesEngine:
    """Optional minutes generator backed by local headless `agy` CLI."""

    provider_name = "agy"
    cache_prefix = "agy_v1"

    def __init__(self, model: str = DEFAULT_AGY_MODEL) -> None:
        self._model = model or DEFAULT_AGY_MODEL

    def generate_minutes(
        self,
        cache_key: str,
        date_str: str,
        start_time_str: str,
        end_time_str: str,
        duration_str: str,
        transcript_body: str,
        bookmarks_count: int,
    ) -> dict:
        MINUTES_CACHE_ROOT.mkdir(parents=True, exist_ok=True)
        cache_path = MINUTES_CACHE_ROOT / f"{self.cache_prefix}_{cache_key}.json"
        if cache_path.exists():
            try:
                cached = json.loads(cache_path.read_text(encoding="utf-8"))
                if cached.get("title") and cached.get("minutes_markdown"):
                    return cached
            except Exception:
                pass

        prompt = render_minutes_prompt(
            date_str=date_str,
            start_time_str=start_time_str,
            end_time_str=end_time_str,
            duration_str=duration_str,
            transcript_body=transcript_body,
            bookmarks_count=bookmarks_count,
        )

        t0 = time.monotonic()
        cmd = [
            AGY_BIN,
            "-p", prompt,
            "--model", self._model,
            "--disable-slash-commands",
            "--output-format", "json",
            "--json-schema", MINUTES_JSON_SCHEMA,
            "--print-timeout", "180s",
        ]
        max_attempts = 3
        proc = None
        for attempt in range(1, max_attempts + 1):
            proc = subprocess.run(
                cmd,
                cwd="/tmp",
                capture_output=True,
                text=True,
                check=False,
            )
            if proc.returncode == 0:
                break
            err_snippet = (proc.stderr or proc.stdout)[:400]
            if attempt < max_attempts:
                wait_s = attempt * 5
                print(
                    f"[agy-minutes] 第 {attempt}/{max_attempts} 次失败 (rc={proc.returncode})，{wait_s}s 后重试: {err_snippet}",
                    flush=True,
                )
                time.sleep(wait_s)
        assert proc is not None
        if proc.returncode != 0:
            raise RuntimeError(f"agy CLI 失败 (rc={proc.returncode}): {(proc.stderr or proc.stdout)[:400]}")

        raw_out = proc.stdout.strip()
        try:
            wrapper = json.loads(raw_out)
        except json.JSONDecodeError as e:
            raise RuntimeError(f"agy CLI 输出非 JSON: {e} | head={raw_out[:300]}")

        structured = wrapper.get("structured_output")
        if not isinstance(structured, dict):
            resp_txt = str(wrapper.get("response") or "").strip()
            structured = _parse_json_object_loose(resp_txt)

        title = sanitize_filename_title(str(structured.get("title") or ""))
        keywords = [str(k).strip() for k in (structured.get("keywords") or []) if str(k).strip()][:8]
        minutes_md = str(structured.get("minutes_markdown") or "").strip()
        if not minutes_md:
            raise RuntimeError("agy CLI 返回空的 minutes_markdown")

        result = {
            "title": title,
            "keywords": keywords,
            "minutes_markdown": minutes_md,
            "model": f"agy-cli/{self._model}",
        }
        cache_path.write_text(json.dumps(result, ensure_ascii=False, indent=2), encoding="utf-8")
        cost = time.monotonic() - t0
        print(f"[agy-minutes] 纪要生成完成 -> 「{title}」 ({cost:.1f}s)", flush=True)
        return result


def build_minutes_engine(provider: str, model: str | None = None):
    p = (provider or "none").strip().lower()
    if p in ("none", "off", "disabled"):
        return None
    if p in ("openai", "openai_compat", "compatible"):
        return OpenAIMinutesEngine(model=model or DEFAULT_LLM_MODEL)
    if p == "agy":
        return AgyMinutesEngine(model=model or DEFAULT_AGY_MODEL)
    raise ValueError(f"不支持的 LLM provider: {provider}（可选：none / openai / agy）")


def _minutes_cache_prefix(provider: str) -> str:
    p = (provider or "none").strip().lower()
    if p in ("openai", "openai_compat", "compatible"):
        return "openai_v1"
    if p == "agy":
        return "agy_v1"
    return ""


# --- Stage 4b: Optional Config-Driven Voice Memo Command Router (OFF by default) --

def _load_memo_route_rules() -> list[dict]:
    if MEMO_ROUTES_CONFIG_PATH is None or not MEMO_ROUTES_CONFIG_PATH.exists():
        return []
    try:
        data = json.loads(MEMO_ROUTES_CONFIG_PATH.read_text(encoding="utf-8"))
        rules = data.get("rules") if isinstance(data, dict) else data
        return rules if isinstance(rules, list) else []
    except Exception as e:
        print(f"[memo-route] 读取自定义路由配置失败: {e}", flush=True)
        return []


def _load_memo_routes() -> dict[str, dict]:
    if not MEMO_ROUTES_STATE_PATH.exists():
        return {}
    try:
        data = json.loads(MEMO_ROUTES_STATE_PATH.read_text(encoding="utf-8"))
        return data if isinstance(data, dict) else {}
    except Exception:
        return {}


def _save_memo_routes(routes: dict[str, dict]) -> None:
    MEMO_ROUTES_STATE_PATH.parent.mkdir(parents=True, exist_ok=True)
    tmp = MEMO_ROUTES_STATE_PATH.with_suffix(".json.tmp")
    tmp.write_text(json.dumps(routes, ensure_ascii=False, indent=2), encoding="utf-8")
    shutil.move(str(tmp), str(MEMO_ROUTES_STATE_PATH))


def _append_markdown_todo(path: Path, item_body: str, stamp: str, today_str: str) -> bool:
    path.parent.mkdir(parents=True, exist_ok=True)
    content = path.read_text(encoding="utf-8") if path.exists() else ""
    content = re.sub(
        r"^(updated:\s*['\"]?)\d{4}-\d{2}-\d{2}(['\"]?)$",
        rf"\g<1>{today_str}\g<2>",
        content,
        count=1,
        flags=re.MULTILINE,
    )
    entry = f"- [ ] {item_body}（Bee 语音 · {stamp}）"
    if content and not content.endswith("\n"):
        content += "\n"
    content += entry + "\n"
    path.write_text(content, encoding="utf-8")
    return True


def route_voice_memo_if_needed(memo_key: str, text: str, start_dt: dt.datetime) -> str | None:
    """Optionally dispatches prefixed voice memos based on `OPENBEE_MEMO_ROUTES_CONFIG`."""
    rules = _load_memo_route_rules()
    if not rules:
        return None

    routes = _load_memo_routes()
    if memo_key in routes:
        return routes[memo_key].get("label")

    cleaned = text.strip()
    if not cleaned:
        return None

    matched_rule: dict | None = None
    body = ""
    for rule in rules:
        pattern_str = str(rule.get("pattern") or "").strip()
        if not pattern_str:
            continue
        try:
            m = re.match(pattern_str, cleaned)
        except re.error:
            continue
        if m:
            body = (m.group(1) if m.lastindex else cleaned).strip(" ，,：:、")
            if body:
                matched_rule = rule
                break

    if not matched_rule:
        return None

    kind = str(matched_rule.get("id") or "custom")
    action = str(matched_rule.get("action") or "append_markdown")
    label = str(matched_rule.get("label") or f"已路由 ({kind})")
    stamp = start_dt.strftime("%Y-%m-%d %H:%M")
    today_str = start_dt.strftime("%Y-%m-%d")

    ok = False
    if action == "append_markdown":
        target = Path(str(matched_rule.get("target") or "")).expanduser()
        if target:
            ok = _append_markdown_todo(target, body, stamp, today_str)
    elif action == "exec_command":
        raw_cmd = matched_rule.get("command") or []
        if isinstance(raw_cmd, list) and raw_cmd:
            cmd = [
                str(arg).replace("{body}", body).replace("{stamp}", stamp).replace("{date}", today_str)
                for arg in raw_cmd
            ]
            proc = subprocess.run(cmd, capture_output=True, text=True, timeout=15, check=False)
            ok = proc.returncode == 0

    if ok:
        routes[memo_key] = {
            "kind": kind,
            "body": body,
            "label": label,
            "routed_at": dt.datetime.now().strftime("%Y-%m-%d %H:%M:%S"),
        }
        _save_memo_routes(routes)
        print(f"[memo-route] {memo_key} -> {kind}: {body}", flush=True)
        return label
    print(f"[memo-route] 路由失败 ({kind})：{body}", flush=True)
    return None


def _transcribe_and_write_notes(
    *,
    date_str: str,
    s_start: dt.datetime,
    s_end: dt.datetime,
    total_dur: float,
    audio_path: Path,
    offset_map: list[tuple[float, float, float]],
    cache_key: str,
    source_chunks_count: int,
    source_desc: str,
    asr,
    bookmarks: list[Bookmark],
    minutes_engine,
    day_notes_dir: Path,
    is_meeting: bool,
    valid_windows: list[tuple[float, float]] | None = None,
) -> dict:
    hhmmss = s_start.strftime("%H%M%S")

    if not getattr(asr, "enabled", True):
        print(
            f"[archive] 仅归档模式（OPENBEE_ASR_PROVIDER=none），已无损导出音频：{audio_path} ({format_duration(total_dur)})",
            flush=True,
        )
        return {
            "date": date_str,
            "title": "会议" if is_meeting else "对话",
            "start": s_start.strftime("%H:%M:%S"),
            "end": s_end.strftime("%H:%M:%S"),
            "duration": format_duration(total_dur),
            "chunks": source_chunks_count,
            "utterances": 0,
            "bookmarks": 0,
            "minutes": None,
            "transcript": None,
            "audio": str(audio_path),
            "is_meeting": is_meeting,
        }

    raw_sents = asr.transcribe_audio_file(
        audio_path,
        cache_key=cache_key,
        duration_s=total_dur,
        enable_vad_compact=True,
    )

    utterances: list[Utterance] = []
    for s in raw_sents:
        abs_start = map_concat_offset_to_wall_epoch(s["rel_start"], offset_map)
        abs_end = map_concat_offset_to_wall_epoch(s["rel_end"], offset_map)
        utterances.append(Utterance(
            abs_start=abs_start,
            abs_end=abs_end,
            text=s["text"],
            speaker=s.get("speaker", ""),
        ))

    s_start_ep = s_start.timestamp()
    s_end_ep = s_end.timestamp()
    if valid_windows:
        matched_bms = [
            b for b in bookmarks
            if any((ws - 5.0) <= b.epoch_s <= (we + 5.0) for ws, we in valid_windows)
        ]
    else:
        matched_bms = [
            b for b in bookmarks
            if (s_start_ep - 5.0) <= b.epoch_s <= (s_end_ep + 5.0)
        ]

    timeline: list[tuple[float, int, object]] = []
    for u in utterances:
        timeline.append((u.abs_start, 0, u))
    for bm in matched_bms:
        timeline.append((bm.epoch_s, 1, bm))
    timeline.sort(key=lambda item: (item[0], item[1]))
    timeline = merge_timeline_paragraphs(timeline)

    transcript_lines: list[str] = []
    if not timeline:
        transcript_lines.append("_（本段未检测到清晰语音）_")
    else:
        for ts_ep, kind, obj in timeline:
            t_str = dt.datetime.fromtimestamp(ts_ep).strftime("%H:%M:%S")
            if kind == 1:
                bm = obj
                transcript_lines.append(f"> ⭐ **`[{t_str}]` 重点标记**（`{bm.source}`）")
            else:
                u = obj
                spk_prefix = f"**{u.speaker}**: " if u.speaker else ""
                transcript_lines.append(f"- `[{t_str}]` {spk_prefix}{u.text}")
    transcript_body = "\n".join(transcript_lines)

    bm_sig = hashlib.sha1(",".join(str(int(b.epoch_s * 1000)) for b in matched_bms).encode()).hexdigest()[:6]
    minutes_data: dict | None = None
    if minutes_engine is not None and utterances:
        try:
            minutes_data = minutes_engine.generate_minutes(
                cache_key=f"{cache_key}_bm{bm_sig}",
                date_str=date_str,
                start_time_str=s_start.strftime("%H:%M:%S"),
                end_time_str=s_end.strftime("%H:%M:%S"),
                duration_str=format_duration(total_dur),
                transcript_body=transcript_body,
                bookmarks_count=len(matched_bms),
            )
        except Exception as e:
            print(f"[minutes] 纪要生成失败（降级仅落转写）{hhmmss}: {e}", flush=True)

    safe_title = sanitize_filename_title(minutes_data["title"]) if minutes_data else ("会议" if is_meeting else "对话")
    base_stem = f"{hhmmss}-{safe_title}"
    transcript_stem = f"{base_stem}-转写"
    minutes_stem = f"{base_stem}-纪要"
    transcript_path = day_notes_dir / f"{transcript_stem}.md"
    minutes_path = day_notes_dir / f"{minutes_stem}.md"

    for old_p in day_notes_dir.glob(f"{hhmmss}-*.md"):
        if old_p not in (transcript_path, minutes_path):
            old_p.unlink(missing_ok=True)

    bm_times_str = "、".join(
        f"`{dt.datetime.fromtimestamp(b.epoch_s).strftime('%H:%M:%S')}`" for b in matched_bms
    )
    mmdd = date_str[5:]
    keywords_yaml = json.dumps(minutes_data.get("keywords", []) if minutes_data else [], ensure_ascii=False)
    min_tags = "[bee, meeting, minutes]" if is_meeting else "[bee, minutes]"
    tr_tags = "[bee, meeting, transcript]" if is_meeting else "[bee, session, transcript]"
    asr_label = getattr(asr, "provider_name", "unknown")

    def _note_link(date_part: str, stem: str, label: str) -> str:
        if WIKILINK_PREFIX:
            return f"[[{WIKILINK_PREFIX}/{date_part}/{stem}|{label}]]"
        return f"[{label}](./{stem}.md)"

    def _related_wikilink(date_part: str, stem: str) -> str:
        if WIKILINK_PREFIX:
            return f"[[{WIKILINK_PREFIX}/{date_part}/{stem}]]"
        return f"[[{stem}]]"

    if minutes_data:
        min_md: list[str] = [
            "---",
            f"title: \"{mmdd} {safe_title}\"",
            f"date: {date_str}",
            f"start_time: \"{s_start.strftime('%Y-%m-%d %H:%M:%S')}\"",
            f"end_time: \"{s_end.strftime('%Y-%m-%d %H:%M:%S')}\"",
            f"duration: \"{format_duration(total_dur)}\"",
            f"bookmarks_count: {len(matched_bms)}",
            f"keywords: {keywords_yaml}",
            f"audio_path: \"{audio_path}\"",
            "source: open-bee-local",
            "kind: minutes",
            f"asr: {asr_label}",
            f"summarizer: \"{minutes_data.get('model', 'llm')}\"",
            f"related: [\"{_related_wikilink(date_str, transcript_stem)}\"]",
            f"tags: {min_tags}",
            "---",
            "",
            f"# {mmdd} {safe_title}",
            "",
            f"- **转写**：{_note_link(date_str, transcript_stem, transcript_stem)}",
            f"- **时间**：`{s_start.strftime('%H:%M:%S')} – {s_end.strftime('%H:%M:%S')}`（共 {format_duration(total_dur)}，{source_desc}）",
            f"- **音频**：[{audio_path.name}](file://{audio_path})",
            f"- **重点标记点**：{bm_times_str if bm_times_str else '无'}",
            "",
            minutes_data["minutes_markdown"].strip(),
            "",
        ]
        minutes_path.write_text("\n".join(min_md), encoding="utf-8")

    related_yaml = f"[\"{_related_wikilink(date_str, minutes_stem)}\"]" if minutes_data else "[]"
    tr_md: list[str] = [
        "---",
        f"title: \"{mmdd} {safe_title}（转写）\"",
        f"date: {date_str}",
        f"start_time: \"{s_start.strftime('%Y-%m-%d %H:%M:%S')}\"",
        f"end_time: \"{s_end.strftime('%Y-%m-%d %H:%M:%S')}\"",
        f"duration: \"{format_duration(total_dur)}\"",
        f"chunks_count: {source_chunks_count}",
        f"bookmarks_count: {len(matched_bms)}",
        f"keywords: {keywords_yaml}",
        f"audio_path: \"{audio_path}\"",
        "source: open-bee-local",
        "kind: transcript",
        f"asr: {asr_label}",
        f"related: {related_yaml}",
        f"tags: {tr_tags}",
        "---",
        "",
        f"# {mmdd} {safe_title}（转写）",
        "",
    ]
    if minutes_data:
        tr_md.append(f"- **纪要**：{_note_link(date_str, minutes_stem, minutes_stem)}")
    tr_md += [
        f"- **完整无损音频**（{source_desc}，共 {format_duration(total_dur)}）：[{audio_path.name}](file://{audio_path})",
        f"- **重点标记点**：{bm_times_str if bm_times_str else '无'}",
        "",
        "## 完整逐字稿",
        "",
        transcript_body,
        "",
    ]
    transcript_path.write_text("\n".join(tr_md), encoding="utf-8")

    return {
        "date": date_str,
        "title": safe_title,
        "start": s_start.strftime("%H:%M:%S"),
        "end": s_end.strftime("%H:%M:%S"),
        "duration": format_duration(total_dur),
        "chunks": source_chunks_count,
        "utterances": len(utterances),
        "bookmarks": len(matched_bms),
        "minutes": str(minutes_path) if minutes_data else None,
        "transcript": str(transcript_path),
        "audio": str(audio_path),
        "is_meeting": is_meeting,
    }


def process_day(
    date_str: str,
    asr,
    bookmarks: list[Bookmark],
    minutes_engine=None,
    include_sessions: bool = True,
    meetings: list[MeetingMarker] | None = None,
    include_unmarked_sessions: bool = False,
) -> dict:
    day_notes_dir = NOTES_BEE_ROOT / date_str
    if getattr(asr, "enabled", True):
        day_notes_dir.mkdir(parents=True, exist_ok=True)

    # 1. Process explicit Voice Memos (`_memo.aac`) independently
    memo_dir = MEMOS_ROOT / date_str
    memo_chunks: list[AudioChunk] = []
    if memo_dir.exists():
        for p in sorted(memo_dir.glob("*.aac")):
            c = parse_chunk(p)
            if c:
                memo_chunks.append(c)

    memo_written = 0
    if memo_chunks and getattr(asr, "enabled", True):
        lines = [
            "---",
            f"date: {date_str}",
            "source: open-bee-local",
            "type: voice-memos",
            f"asr: {getattr(asr, 'provider_name', 'unknown')}",
            "tags: [bee, memo, voice]",
            "---",
            "",
            f"# Bee 语音备忘 · {date_str}",
            "",
        ]
        for mc in memo_chunks:
            ckey = f"memo_{mc.path.stem}_{mc.size_bytes}"
            sents = asr.transcribe_audio_file(mc.path, cache_key=ckey, duration_s=mc.duration_s)
            text = "".join(s["text"] for s in sents).strip() or "（未检测到清晰语音）"
            route_label = route_voice_memo_if_needed(ckey, text, mc.start_dt)
            ts_label = mc.start_dt.strftime("%H:%M:%S")
            lines.append(f"## {ts_label}（{format_duration(mc.duration_s)}）")
            lines.append(f"- 原始音频：[{mc.path.name}](file://{mc.path})")
            lines.append(f"- 转写：{text}")
            if route_label:
                lines.append(f"- 口令路由：{route_label}")
            lines.append("")
            memo_written += 1
        (day_notes_dir / "memos.md").write_text("\n".join(lines), encoding="utf-8")

    if not include_sessions:
        return {
            "date": date_str,
            "memos": memo_written,
            "sessions": [],
        }

    session_summaries: list[dict] = []

    # 2A. Default mode: extract & transcribe ONLY explicitly marked meetings (`meetings.jsonl`).
    # Unmarked everyday chunks stay untouched in `chunks/` as raw archive and NEVER trigger ASR.
    if not include_unmarked_sessions:
        day_meetings = [m for m in (meetings if meetings is not None else load_meetings()) if m.date_str == date_str]
        for mtg in day_meetings:
            overlapping = collect_chunks_for_meeting(mtg)
            if not overlapping:
                print(
                    f"[meeting] {date_str} {mtg.start_dt.strftime('%H:%M:%S')}-{mtg.end_dt.strftime('%H:%M:%S')} "
                    f"暂未找到重叠音频分片，等待同步补传",
                    flush=True,
                )
                continue
            stamp = mtg.start_dt.strftime("%Y%m%d_%H%M%S")
            meeting_audio = MEETINGS_ROOT / date_str / f"meeting_{stamp}.aac"
            extracted_dur, offset_map, content_sig = extract_meeting_audio_lossless(
                mtg, overlapping, meeting_audio
            )
            if extracted_dur < 1.0 or not content_sig:
                continue
            ckey = f"meeting_{stamp}_{content_sig}"
            pause_count = max(0, len(mtg.segments) - 1)
            pause_desc = f" · 跳过 {pause_count} 次暂停" if pause_count > 0 else ""
            try:
                summary = _transcribe_and_write_notes(
                    date_str=date_str,
                    s_start=mtg.start_dt,
                    s_end=mtg.end_dt,
                    total_dur=extracted_dur,
                    audio_path=meeting_audio,
                    offset_map=offset_map,
                    cache_key=ckey,
                    source_chunks_count=len(overlapping),
                    source_desc=f"会议标记精准剥离 · {len(overlapping)} 个底稿分片{pause_desc}",
                    asr=asr,
                    bookmarks=bookmarks,
                    minutes_engine=minutes_engine,
                    day_notes_dir=day_notes_dir,
                    is_meeting=True,
                    valid_windows=mtg.segments,
                )
                session_summaries.append(summary)
            except Exception as e:
                print(
                    f"[meeting] 跳过异常会议 {date_str} {mtg.start_dt.strftime('%H:%M:%S')}: {e}",
                    flush=True,
                )
        return {
            "date": date_str,
            "memos": memo_written,
            "sessions": session_summaries,
        }

    # 2B. Opt-in fallback (`--include-unmarked`): stitch and transcribe all unmarked regular chunks.
    chunk_dir = CHUNKS_ROOT / date_str
    regular_chunks: list[AudioChunk] = []
    if chunk_dir.exists():
        for p in sorted(chunk_dir.glob("*.aac")):
            c = parse_chunk(p)
            if c and not c.is_memo:
                regular_chunks.append(c)

    sessions = stitch_sessions(regular_chunks, max_gap_s=SESSION_GAP_SECONDS)
    for sess_chunks in sessions:
        s_start = sess_chunks[0].start_dt
        s_end = sess_chunks[-1].end_dt
        total_dur = sum(c.duration_s for c in sess_chunks)
        stamp = s_start.strftime("%Y%m%d_%H%M%S")

        stitched_audio = SESSIONS_ROOT / date_str / f"session_{stamp}.aac"
        concatenate_adts_lossless(sess_chunks, stitched_audio)
        offset_map = build_offset_map(sess_chunks)
        ckey = session_cache_key(stamp, sess_chunks)
        summary = _transcribe_and_write_notes(
            date_str=date_str,
            s_start=s_start,
            s_end=s_end,
            total_dur=total_dur,
            audio_path=stitched_audio,
            offset_map=offset_map,
            cache_key=ckey,
            source_chunks_count=len(sess_chunks),
            source_desc=f"{len(sess_chunks)} 段直拼",
            asr=asr,
            bookmarks=bookmarks,
            minutes_engine=minutes_engine,
            day_notes_dir=day_notes_dir,
            is_meeting=False,
        )
        session_summaries.append(summary)

    return {
        "date": date_str,
        "memos": memo_written,
        "sessions": session_summaries,
    }


def rebuild_index() -> None:
    if not NOTES_BEE_ROOT.exists():
        return
    day_dirs = sorted(
        [p for p in NOTES_BEE_ROOT.iterdir() if p.is_dir() and re.match(r"^\d{4}-\d{2}-\d{2}$", p.name)],
        reverse=True,
    )
    if not day_dirs:
        return
    lines = [
        "---",
        "type: index",
        "source: open-bee-local",
        f"updated_at: \"{dt.datetime.now().strftime('%Y-%m-%d %H:%M:%S')}\"",
        "---",
        "",
        "# Open-Bee 本地录音、纪要与转写索引",
        "",
        f"音频归档目录：`{AUDIO_ROOT}`（`meetings/`、`sessions/`、`memos/`）。",
        "",
    ]
    def _idx_link(day_name: str, stem: str, label: str) -> str:
        if WIKILINK_PREFIX:
            return f"[[{WIKILINK_PREFIX}/{day_name}/{stem}|{label}]]"
        return f"[{label}](./{day_name}/{stem}.md)"

    for d in day_dirs[:30]:
        lines.append(f"## {d.name}")
        memo_md = d / "memos.md"
        if memo_md.exists():
            lines.append(f"- 📝 语音备忘：{_idx_link(d.name, 'memos', '当日语音备忘')}")

        seen_prefixes: set[str] = set()
        for min_note in sorted(d.glob("*-纪要.md"), reverse=True):
            prefix = min_note.stem[:-3]
            seen_prefixes.add(prefix)
            tr_note = d / f"{prefix}-转写.md"
            display = prefix.replace("-", " ", 1)
            if tr_note.exists():
                lines.append(
                    f"- 🎙️ {_idx_link(d.name, min_note.stem, display)}（{_idx_link(d.name, tr_note.stem, '转写')}）"
                )
            else:
                lines.append(f"- 🎙️ {_idx_link(d.name, min_note.stem, display)}")

        for tr_note in sorted(d.glob("*-转写.md"), reverse=True):
            prefix = tr_note.stem[:-3]
            if prefix in seen_prefixes:
                continue
            lines.append(f"- 🎙️ {_idx_link(d.name, tr_note.stem, tr_note.stem)}")

        for legacy in sorted(d.glob("*-对话.md"), reverse=True):
            lines.append(f"- 🎙️ {_idx_link(d.name, legacy.stem, legacy.stem)}")

        lines.append("")
    (NOTES_BEE_ROOT / "INDEX.md").write_text("\n".join(lines), encoding="utf-8")


def auto_push_notes_bee() -> None:
    """Opt-in (`OPENBEE_AUTO_GIT_PUSH=true`): commits & pushes ONLY `OPENBEE_NOTES_DIR`
    inside its enclosing git repository. Disabled by default for safety.
    """
    if not AUTO_GIT_PUSH or not NOTES_BEE_ROOT.exists():
        return

    env = os.environ.copy()
    env["GIT_TERMINAL_PROMPT"] = "0"
    env.setdefault("GIT_SSH_COMMAND", "ssh -o BatchMode=yes -o ConnectTimeout=15")

    top = subprocess.run(
        ["git", "-C", str(NOTES_BEE_ROOT), "rev-parse", "--show-toplevel"],
        capture_output=True,
        text=True,
        timeout=10,
        env=env,
        check=False,
    )
    if top.returncode != 0 or not top.stdout.strip():
        return
    repo_root = Path(top.stdout.strip()).resolve()
    try:
        rel_target = str(NOTES_BEE_ROOT.resolve().relative_to(repo_root))
    except ValueError:
        return
    if not rel_target or rel_target == ".":
        rel_target = "."

    def _git(args: list[str], timeout: int = 30) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            ["git", "-C", str(repo_root)] + args,
            capture_output=True,
            text=True,
            timeout=timeout,
            env=env,
            check=False,
        )

    try:
        st = _git(["status", "--porcelain", "--", rel_target], timeout=10)
        if st.returncode != 0 or not st.stdout.strip():
            return

        add_res = _git(["add", "--", rel_target], timeout=10)
        if add_res.returncode != 0:
            print(f"[git-sync] git add {rel_target} 失败: {add_res.stderr.strip()}", flush=True)
            return

        stamp = dt.datetime.now().strftime("%Y-%m-%d %H:%M")
        ci_res = _git(["commit", "-m", f"open-bee: auto-sync {stamp}", "--", rel_target], timeout=15)
        if ci_res.returncode != 0:
            if "nothing to commit" not in (ci_res.stdout + ci_res.stderr):
                print(f"[git-sync] git commit 失败: {(ci_res.stderr or ci_res.stdout).strip()}", flush=True)
            return

        push_res = _git(["push", "origin", "HEAD"], timeout=35)
        if push_res.returncode == 0:
            print(f"[git-sync] 已自动推送 {rel_target} 最新纪要/备忘到远端仓库", flush=True)
            return

        err_txt = (push_res.stderr or push_res.stdout).strip()
        if "rejected" in err_txt or "non-fast-forward" in err_txt or "fetch first" in err_txt:
            pull_res = _git(["pull", "--rebase", "--autostash", "origin", "HEAD"], timeout=35)
            if pull_res.returncode == 0:
                retry = _git(["push", "origin", "HEAD"], timeout=35)
                if retry.returncode == 0:
                    print(f"[git-sync] rebase 后已自动推送 {rel_target} 到远端仓库", flush=True)
                    return
                err_txt = (retry.stderr or retry.stdout).strip()
        print(f"[git-sync] 本地已提交 {rel_target}，推送暂缓（{err_txt.splitlines()[0] if err_txt else 'unknown'}）", flush=True)
    except Exception as e:
        print(f"[git-sync] 自动推送异常（不影响本地落盘）: {e}", flush=True)


def run_once(
    do_pull: bool,
    target_date: str | None,
    use_speaker: bool,
    generate_minutes: bool = True,
    asr_provider: str = DEFAULT_ASR_PROVIDER,
    llm_provider: str = DEFAULT_LLM_PROVIDER,
    llm_model: str | None = None,
    device_udid: str | None = None,
    include_sessions: bool = True,
    include_unmarked_sessions: bool = False,
) -> list[dict]:
    AUDIO_ROOT.mkdir(parents=True, exist_ok=True)
    with INGEST_LOCK_PATH.open("w") as lock_f:
        fcntl.flock(lock_f.fileno(), fcntl.LOCK_EX)
        try:
            if do_pull:
                pull_from_iphone(target_date=target_date, device_udid=device_udid)

            bookmarks = load_bookmarks()
            meetings = load_meetings()
            asr = build_asr_engine(asr_provider, use_speaker=use_speaker)
            minutes_engine = (
                build_minutes_engine(llm_provider, model=llm_model)
                if (generate_minutes and include_sessions and asr.enabled)
                else None
            )

            dates: set[str] = set()
            if MEMOS_ROOT.exists():
                for d in MEMOS_ROOT.iterdir():
                    if d.is_dir() and re.match(r"^\d{4}-\d{2}-\d{2}$", d.name):
                        dates.add(d.name)
            if include_sessions:
                if include_unmarked_sessions:
                    if CHUNKS_ROOT.exists():
                        for d in CHUNKS_ROOT.iterdir():
                            if d.is_dir() and re.match(r"^\d{4}-\d{2}-\d{2}$", d.name):
                                dates.add(d.name)
                else:
                    for m in meetings:
                        dates.add(m.date_str)
            if target_date:
                dates = {d for d in dates if d == target_date}

            results = []
            for day in sorted(dates):
                res = process_day(
                    day,
                    asr=asr,
                    bookmarks=bookmarks,
                    minutes_engine=minutes_engine,
                    include_sessions=include_sessions,
                    meetings=meetings,
                    include_unmarked_sessions=include_unmarked_sessions,
                )
                results.append(res)
                if include_sessions:
                    kind_txt = "场会议" if not include_unmarked_sessions else "场会话"
                    print(
                        f"[done] {day}: {len(res['sessions'])} {kind_txt}, {res['memos']} 条语音备忘",
                        flush=True,
                    )
                else:
                    print(f"[done-memo] {day}: {res['memos']} 条语音备忘已更新", flush=True)
            rebuild_index()
            auto_push_notes_bee()
            return results
        finally:
            fcntl.flock(lock_f.fileno(), fcntl.LOCK_UN)


# --- Stage 5: Local LAN Sync Receiver (`--serve` + Bonjour `_beerecorder._tcp`) --

def derive_lan_sync_token(secrets_path: Path = DEVICE_SECRETS_PATH) -> str:
    """Derives shared LAN auth token deterministically from `device_secrets.json`."""
    if not secrets_path.exists():
        raise RuntimeError(
            f"未找到 {secrets_path}，无法派生局域网同步鉴权 Token。\n"
            f"请先提取或复制 device_secrets.json（参考 device_secrets.example.json），或在 .env 设置 OPENBEE_SECRETS_PATH。"
        )
    data = json.loads(secrets_path.read_text(encoding="utf-8"))
    key_hex = str(data.get("aes_ctr_key_hex") or "").strip().lower()
    if len(key_hex) != 32:
        raise RuntimeError(f"{secrets_path} 中 aes_ctr_key_hex 长度异常（应为 32 位十六进制字符串）")
    return hashlib.sha256(f"{key_hex}:bee-lan-sync-v1".encode("utf-8")).hexdigest()


def get_local_hostname() -> str:
    if shutil.which("scutil"):
        try:
            out = subprocess.run(
                ["scutil", "--get", "LocalHostName"],
                capture_output=True,
                text=True,
                timeout=5,
                check=False,
            )
            name = out.stdout.strip()
            if name:
                return name
        except Exception:
            pass
    return socket.gethostname().removesuffix(".local")


def find_pending_session_dates(
    target_dates: list[str] | None = None,
    asr_provider: str = DEFAULT_ASR_PROVIDER,
    llm_provider: str = DEFAULT_LLM_PROVIDER,
) -> tuple[list[str], int]:
    """Scans explicitly marked meetings (`meetings.jsonl`) and returns
    `(dates_with_pending_meetings, total_pending_meetings)`.
    Unmarked raw chunks are archive-only and NEVER queued for ASR.
    """
    meetings = load_meetings()
    if not meetings:
        return [], 0

    asr_prefix = _asr_cache_prefix(asr_provider)
    min_prefix = _minutes_cache_prefix(llm_provider)
    bookmarks = load_bookmarks()
    pending_by_day: dict[str, int] = {}

    for mtg in meetings:
        day_str = mtg.date_str
        if target_dates and day_str not in target_dates:
            continue
        overlapping = collect_chunks_for_meeting(mtg)
        if not overlapping:
            continue

        stamp = mtg.start_dt.strftime("%Y%m%d_%H%M%S")
        hhmmss = mtg.start_dt.strftime("%H%M%S")
        meeting_audio = MEETINGS_ROOT / day_str / f"meeting_{stamp}.aac"
        extracted_dur, _, content_sig = extract_meeting_audio_lossless(mtg, overlapping, meeting_audio)
        if extracted_dur < 1.0 or not content_sig:
            continue

        if asr_prefix == "none":
            continue

        ckey = f"meeting_{stamp}_{content_sig}"
        asr_cache = CACHE_ROOT / f"{asr_prefix}_{ckey}.json"
        if not asr_cache.exists():
            pending_by_day[day_str] = pending_by_day.get(day_str, 0) + 1
            continue

        try:
            cached_sents = json.loads(asr_cache.read_text(encoding="utf-8"))
        except Exception:
            pending_by_day[day_str] = pending_by_day.get(day_str, 0) + 1
            continue
        if not cached_sents:
            continue

        if min_prefix:
            matched_bms = [
                b for b in bookmarks
                if any((ws - 5.0) <= b.epoch_s <= (we + 5.0) for ws, we in mtg.segments)
            ]
            bm_sig = hashlib.sha1(
                ",".join(str(int(b.epoch_s * 1000)) for b in matched_bms).encode()
            ).hexdigest()[:6]
            min_cache = MINUTES_CACHE_ROOT / f"{min_prefix}_{ckey}_bm{bm_sig}.json"
            day_notes_dir = NOTES_BEE_ROOT / day_str
            has_note = day_notes_dir.exists() and any(day_notes_dir.glob(f"{hhmmss}-*-纪要.md"))
            if not min_cache.exists() or not has_note:
                pending_by_day[day_str] = pending_by_day.get(day_str, 0) + 1

    pending_dates = sorted(pending_by_day.keys())
    pending_total = sum(pending_by_day.values())
    return pending_dates, pending_total


def build_local_manifest() -> dict:
    files: dict[str, int] = {}
    for root in (CHUNKS_ROOT, MEMOS_ROOT):
        if not root.exists():
            continue
        for day_dir in root.iterdir():
            if not day_dir.is_dir() or not DATE_DIR_RE.match(day_dir.name):
                continue
            for p in day_dir.glob("*.aac"):
                try:
                    sz = p.stat().st_size
                except OSError:
                    continue
                if sz > 0:
                    files[f"{day_dir.name}/{p.name}"] = sz

    bm_sha1 = ""
    if BOOKMARKS_LOCAL.exists():
        try:
            bm_sha1 = hashlib.sha1(BOOKMARKS_LOCAL.read_bytes()).hexdigest()
        except OSError:
            pass

    mtg_sha1 = ""
    if MEETINGS_LOCAL.exists():
        try:
            mtg_sha1 = hashlib.sha1(MEETINGS_LOCAL.read_bytes()).hexdigest()
        except OSError:
            pass

    return {
        "files": files,
        "bookmarks_sha1": bm_sha1,
        "meetings_sha1": mtg_sha1,
    }


class DebouncedIngestScheduler:
    """Automatic scheduler for `--serve`:
    - Marked meetings (`meetings.jsonl`): automatically extracts lossless meeting audio and runs
      the configured ASR + LLM minutes pipeline after a short debounce.
    - Voice memos (`_memo.aac`): automatically transcribed into `memos.md` after 10s debounce.
    - Unmarked regular chunks (`.aac`): stored silently on disk as raw archive; NEVER triggers ASR
      unless the chunk overlaps an explicitly marked meeting.
    """

    MEMO_DELAY_SECONDS = 10.0
    MEETING_DELAY_SECONDS = 3.0

    def __init__(
        self,
        use_speaker: bool,
        generate_minutes: bool,
        asr_provider: str,
        llm_provider: str,
        llm_model: str | None,
    ) -> None:
        self._use_speaker = use_speaker
        self._generate_minutes = generate_minutes
        self._asr_provider = asr_provider
        self._llm_provider = llm_provider
        self._llm_model = llm_model
        self._cond = threading.Condition()
        self._memo_deadlines: dict[str, float] = {}
        self._meeting_deadlines: dict[str, float] = {}
        self._manual_session_dates: set[str] = set()
        self._stopped = False
        self._thread = threading.Thread(target=self._loop, name="bee-ingest-worker", daemon=True)
        self._thread.start()

    def schedule_memo(self, day: str, delay_s: float | None = None) -> None:
        if not DATE_DIR_RE.match(day):
            return
        d = self.MEMO_DELAY_SECONDS if delay_s is None else max(0.2, delay_s)
        with self._cond:
            self._memo_deadlines[day] = time.monotonic() + d
            self._cond.notify_all()

    def schedule_meeting(self, day: str, delay_s: float | None = None) -> None:
        if not DATE_DIR_RE.match(day):
            return
        d = self.MEETING_DELAY_SECONDS if delay_s is None else max(0.2, delay_s)
        with self._cond:
            self._meeting_deadlines[day] = time.monotonic() + d
            self._cond.notify_all()

    def schedule_uncached_memos_on_startup(self) -> None:
        asr_prefix = _asr_cache_prefix(self._asr_provider)
        if asr_prefix == "none" or not MEMOS_ROOT.exists():
            return
        for day_dir in sorted(MEMOS_ROOT.iterdir(), reverse=True)[:7]:
            if not day_dir.is_dir() or not DATE_DIR_RE.match(day_dir.name):
                continue
            for p in day_dir.glob("*.aac"):
                c = parse_chunk(p)
                if not c:
                    continue
                ckey = f"memo_{c.path.stem}_{c.size_bytes}"
                if not (CACHE_ROOT / f"{asr_prefix}_{ckey}.json").exists():
                    self.schedule_memo(day_dir.name, delay_s=2.0)
                    break

    def schedule_uncached_meetings_on_startup(self) -> None:
        pending_dates, _ = find_pending_session_dates(
            asr_provider=self._asr_provider,
            llm_provider=self._llm_provider if self._generate_minutes else "none",
        )
        for d in pending_dates:
            self.schedule_meeting(d, delay_s=3.0)

    def trigger_immediate(self, dates: list[str] | set[str]) -> list[str]:
        valid = [d for d in dates if DATE_DIR_RE.match(d)]
        with self._cond:
            self._manual_session_dates.update(valid)
            self._cond.notify_all()
            return sorted(self._manual_session_dates)

    def stop(self) -> None:
        with self._cond:
            self._stopped = True
            self._cond.notify_all()

    def _loop(self) -> None:
        while True:
            task_kind = ""
            task_day = ""
            with self._cond:
                while (
                    not self._stopped
                    and not self._memo_deadlines
                    and not self._meeting_deadlines
                    and not self._manual_session_dates
                ):
                    self._cond.wait()
                if self._stopped:
                    return

                if self._manual_session_dates:
                    task_kind = "meeting"
                    task_day = sorted(self._manual_session_dates)[0]
                    self._manual_session_dates.discard(task_day)
                    self._meeting_deadlines.pop(task_day, None)
                    self._memo_deadlines.pop(task_day, None)
                else:
                    now = time.monotonic()
                    candidates: list[tuple[float, str, str]] = []
                    for d, dl in self._meeting_deadlines.items():
                        candidates.append((dl, "meeting", d))
                    for d, dl in self._memo_deadlines.items():
                        candidates.append((dl, "memo", d))
                    next_dl, next_kind, next_day = min(candidates, key=lambda x: x[0])
                    wait_s = next_dl - now
                    if wait_s > 0:
                        self._cond.wait(timeout=wait_s)
                        continue
                    task_kind = next_kind
                    task_day = next_day
                    if task_kind == "meeting":
                        self._meeting_deadlines.pop(task_day, None)
                        self._memo_deadlines.pop(task_day, None)
                    else:
                        self._memo_deadlines.pop(task_day, None)

            try:
                if task_kind == "memo":
                    print(f"[lan-ingest] 处理 {task_day} 语音备忘...", flush=True)
                    run_once(
                        do_pull=False,
                        target_date=task_day,
                        use_speaker=self._use_speaker,
                        generate_minutes=False,
                        asr_provider=self._asr_provider,
                        llm_provider="none",
                        include_sessions=False,
                    )
                else:
                    print(
                        f"[lan-ingest] 处理 {task_day} 已标记会议 "
                        f"(asr={self._asr_provider}, llm={self._llm_provider if self._generate_minutes else 'none'})...",
                        flush=True,
                    )
                    run_once(
                        do_pull=False,
                        target_date=task_day,
                        use_speaker=self._use_speaker,
                        generate_minutes=self._generate_minutes,
                        asr_provider=self._asr_provider,
                        llm_provider=self._llm_provider,
                        llm_model=self._llm_model,
                        include_sessions=True,
                        include_unmarked_sessions=False,
                    )
            except Exception as e:
                print(f"[lan-ingest] 处理 {task_day} ({task_kind}) 失败: {e}", flush=True)


def _start_mdns_advertiser(local_name: str, fqdn: str, port: int):
    """Advertises `_beerecorder._tcp` via macOS `dns-sd` or optional Python `zeroconf`."""
    dns_sd_bin = shutil.which("dns-sd") or "/usr/bin/dns-sd"
    if os.path.exists(dns_sd_bin):
        proc = subprocess.Popen(
            [
                dns_sd_bin, "-R",
                local_name,
                LAN_SYNC_BONJOUR_TYPE,
                "local",
                str(port),
                f"host={fqdn}",
                f"port={port}",
                "ver=1",
            ],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )

        def _stop_dnssd() -> None:
            if proc.poll() is None:
                proc.terminate()
                try:
                    proc.wait(timeout=2)
                except subprocess.TimeoutExpired:
                    proc.kill()

        return _stop_dnssd

    # Cross-platform fallback via optional `zeroconf` package
    try:
        from zeroconf import ServiceInfo, Zeroconf  # type: ignore

        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        try:
            s.connect(("8.8.8.8", 80))
            local_ip = s.getsockname()[0]
        finally:
            s.close()

        zc = Zeroconf()
        info = ServiceInfo(
            f"{LAN_SYNC_BONJOUR_TYPE}.local.",
            f"{local_name}.{LAN_SYNC_BONJOUR_TYPE}.local.",
            addresses=[socket.inet_aton(local_ip)],
            port=port,
            properties={"host": local_ip, "port": str(port), "ver": "1"},
            server=f"{fqdn}.",
        )
        zc.register_service(info)

        def _stop_zc() -> None:
            try:
                zc.unregister_service(info)
                zc.close()
            except Exception:
                pass

        return _stop_zc
    except Exception:
        print(
            "[lan-sync] 未检测到 dns-sd 或 zeroconf，跳过 mDNS 自动发现；"
            "可在手机 App「高级与诊断」中手动填写本机局域网 IP:端口。",
            flush=True,
        )
        return lambda: None


def run_lan_server(
    port: int,
    use_speaker: bool,
    generate_minutes: bool,
    asr_provider: str = DEFAULT_ASR_PROVIDER,
    llm_provider: str = DEFAULT_LLM_PROVIDER,
    llm_model: str | None = None,
) -> None:
    CHUNKS_ROOT.mkdir(parents=True, exist_ok=True)
    MEMOS_ROOT.mkdir(parents=True, exist_ok=True)
    MEETINGS_ROOT.mkdir(parents=True, exist_ok=True)

    auth_token = derive_lan_sync_token()
    local_name = get_local_hostname()
    fqdn = f"{local_name}.local"
    scheduler = DebouncedIngestScheduler(
        use_speaker=use_speaker,
        generate_minutes=generate_minutes,
        asr_provider=asr_provider,
        llm_provider=llm_provider,
        llm_model=llm_model,
    )
    scheduler.schedule_uncached_memos_on_startup()
    scheduler.schedule_uncached_meetings_on_startup()
    io_lock = threading.Lock()

    class BeeLanSyncHandler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, format: str, *args) -> None:
            # Suppress noisy default HTTP logs; emit concise structured logs in handlers.
            return

        def _send_json(self, status: int, payload: dict) -> None:
            raw = json.dumps(payload, ensure_ascii=False).encode("utf-8")
            self.send_response(status)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(raw)))
            self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write(raw)

        def _check_auth(self) -> bool:
            provided = (self.headers.get("X-Bee-Token") or "").strip()
            if not provided or not hmac.compare_digest(provided, auth_token):
                self._send_json(401, {"ok": False, "error": "unauthorized"})
                return False
            return True

        def _read_body(self) -> bytes | None:
            try:
                length = int(self.headers.get("Content-Length") or "0")
            except ValueError:
                self._send_json(400, {"ok": False, "error": "invalid content-length"})
                return None
            if length < 0 or length > LAN_SYNC_MAX_UPLOAD_BYTES:
                self._send_json(413, {"ok": False, "error": "payload too large"})
                return None
            return self.rfile.read(length) if length > 0 else b""

        def do_GET(self) -> None:
            if not self._check_auth():
                return
            path = urlparse(self.path).path
            if path == "/v1/ping":
                self._send_json(200, {
                    "ok": True,
                    "host": local_name,
                    "fqdn": fqdn,
                    "port": port,
                })
                return
            if path == "/v1/manifest":
                with io_lock:
                    manifest = build_local_manifest()
                self._send_json(200, manifest)
                return
            self._send_json(404, {"ok": False, "error": "not found"})

        def do_PUT(self) -> None:
            if not self._check_auth():
                return
            path = urlparse(self.path).path

            if path == "/v1/bookmarks":
                body = self._read_body()
                if body is None:
                    return
                try:
                    text = body.decode("utf-8")
                except UnicodeDecodeError:
                    self._send_json(400, {"ok": False, "error": "invalid utf-8"})
                    return

                with io_lock:
                    old_bytes = BOOKMARKS_LOCAL.read_bytes() if BOOKMARKS_LOCAL.exists() else b""
                    old_text = old_bytes.decode("utf-8", errors="ignore") if old_bytes else ""
                    merged = merge_bookmarks_jsonl(old_text, text)
                    if merged is None:
                        self._send_json(400, {"ok": False, "error": "malformed jsonl"})
                        return
                    merged_text, active_count, changed_dates, changed_any = merged
                    merged_bytes = merged_text.encode("utf-8")
                    sha1 = hashlib.sha1(merged_bytes).hexdigest()
                    if not changed_any and old_bytes:
                        self._send_json(200, {"ok": True, "count": active_count, "sha1": sha1, "duplicate": True})
                        return

                    BOOKMARKS_LOCAL.parent.mkdir(parents=True, exist_ok=True)
                    tmp = BOOKMARKS_LOCAL.with_suffix(".jsonl.tmp")
                    tmp.write_bytes(merged_bytes)
                    shutil.move(str(tmp), str(BOOKMARKS_LOCAL))

                print(f"[lan-sync] 已合并 bookmarks.jsonl（共 {active_count} 条有效，变动日期 {sorted(changed_dates)}）", flush=True)
                self._send_json(200, {"ok": True, "count": active_count, "sha1": sha1, "changed_dates": sorted(changed_dates)})
                return

            if path == "/v1/meetings":
                body = self._read_body()
                if body is None:
                    return
                try:
                    text = body.decode("utf-8")
                except UnicodeDecodeError:
                    self._send_json(400, {"ok": False, "error": "invalid utf-8"})
                    return

                with io_lock:
                    old_bytes = MEETINGS_LOCAL.read_bytes() if MEETINGS_LOCAL.exists() else b""
                    old_text = old_bytes.decode("utf-8", errors="ignore") if old_bytes else ""
                    merged = merge_meetings_jsonl(old_text, text)
                    if merged is None:
                        self._send_json(400, {"ok": False, "error": "malformed jsonl"})
                        return
                    merged_text, active_count, added_dates, changed_any = merged
                    merged_bytes = merged_text.encode("utf-8")
                    sha1 = hashlib.sha1(merged_bytes).hexdigest()
                    if not changed_any and old_bytes:
                        self._send_json(200, {"ok": True, "count": active_count, "sha1": sha1, "duplicate": True})
                        return

                    MEETINGS_LOCAL.parent.mkdir(parents=True, exist_ok=True)
                    tmp = MEETINGS_LOCAL.with_suffix(".jsonl.tmp")
                    tmp.write_bytes(merged_bytes)
                    shutil.move(str(tmp), str(MEETINGS_LOCAL))

                for d in sorted(added_dates):
                    scheduler.schedule_meeting(d)

                print(
                    f"[lan-sync] 已合并 meetings.jsonl（共 {active_count} 场有效，新增/更新日期 {sorted(added_dates)}）",
                    flush=True,
                )
                self._send_json(200, {"ok": True, "count": active_count, "sha1": sha1, "scheduled_dates": sorted(added_dates)})
                return

            if path.startswith("/v1/file/"):
                rest = path[len("/v1/file/"):]
                parts = rest.split("/")
                if len(parts) != 2:
                    self._send_json(400, {"ok": False, "error": "invalid file path"})
                    return
                day_str = unquote(parts[0])
                fname = unquote(parts[1])
                if not DATE_DIR_RE.match(day_str) or not FILENAME_RE.match(fname):
                    self._send_json(400, {"ok": False, "error": "invalid day or filename"})
                    return

                body = self._read_body()
                if body is None:
                    return
                if len(body) == 0:
                    self._send_json(400, {"ok": False, "error": "empty audio file"})
                    return

                is_memo = "_memo." in fname
                dest_root = MEMOS_ROOT if is_memo else CHUNKS_ROOT
                dest_dir = dest_root / day_str
                dest = dest_dir / fname
                with io_lock:
                    if dest.exists() and dest.stat().st_size == len(body) and dest.read_bytes() == body:
                        self._send_json(200, {"ok": True, "saved": f"{day_str}/{fname}", "bytes": len(body), "duplicate": True})
                        return
                    dest_dir.mkdir(parents=True, exist_ok=True)
                    tmp = dest.with_suffix(".aac.tmp")
                    tmp.write_bytes(body)
                    shutil.move(str(tmp), str(dest))

                print(f"[lan-sync] 收到 {day_str}/{fname}（{len(body)} B）", flush=True)
                if is_memo and len(body) >= MIN_MEMO_BYTES:
                    scheduler.schedule_memo(day_str)
                elif (not is_memo) and len(body) >= MIN_CHUNK_BYTES:
                    # Only trigger ASR if this newly arrived chunk overlaps an explicitly marked meeting.
                    # All unmarked regular chunks stay silent raw archive on disk.
                    ch = parse_chunk(dest)
                    if ch:
                        for mtg in load_meetings():
                            if mtg.overlaps_range(ch.start_epoch, ch.end_epoch, pad_s=0.5):
                                scheduler.schedule_meeting(mtg.date_str, delay_s=5.0)
                                break

                self._send_json(200, {"ok": True, "saved": f"{day_str}/{fname}", "bytes": len(body)})
                return

            self._send_json(404, {"ok": False, "error": "not found"})

        def do_POST(self) -> None:
            if not self._check_auth():
                return
            path = urlparse(self.path).path
            if path == "/v1/trigger":
                body = self._read_body()
                if body is None:
                    return
                requested_dates: list[str] = []
                if body:
                    try:
                        obj = json.loads(body.decode("utf-8"))
                        raw_dates = obj.get("dates") or []
                        if isinstance(raw_dates, list):
                            requested_dates = [str(d) for d in raw_dates if isinstance(d, str)]
                    except Exception:
                        pass

                with io_lock:
                    pending_dates, pending_sessions = find_pending_session_dates(
                        target_dates=requested_dates if requested_dates else None,
                        asr_provider=asr_provider,
                        llm_provider=llm_provider if generate_minutes else "none",
                    )
                queued = scheduler.trigger_immediate(pending_dates) if pending_dates else []
                print(
                    f"[lan-sync] 收到手动生成纪要指令：待处理 {len(pending_dates)} 天 / {pending_sessions} 场 ({pending_dates})",
                    flush=True,
                )
                self._send_json(200, {
                    "ok": True,
                    "queued_dates": queued,
                    "pending_dates": pending_dates,
                    "pending_sessions": pending_sessions,
                })
                return
            self._send_json(404, {"ok": False, "error": "not found"})

    stop_mdns = _start_mdns_advertiser(local_name, fqdn, port)

    def _cleanup() -> None:
        scheduler.stop()
        stop_mdns()

    atexit.register(_cleanup)

    class ReusableThreadingHTTPServer(ThreadingHTTPServer):
        allow_reuse_address = True
        daemon_threads = True

    server = ReusableThreadingHTTPServer(("0.0.0.0", port), BeeLanSyncHandler)

    def _handle_signal(signum, _frame) -> None:
        print(f"[lan-sync] 收到信号 {signum}，正在优雅退出...", flush=True)
        threading.Thread(target=server.shutdown, daemon=True).start()

    signal.signal(signal.SIGTERM, _handle_signal)
    signal.signal(signal.SIGINT, _handle_signal)

    print(
        f"[lan-sync] Open-Bee 局域网接收服务已启动：http://{fqdn}:{port} "
        f"(mDNS={LAN_SYNC_BONJOUR_TYPE}, asr={asr_provider}, llm={llm_provider if generate_minutes else 'none'}, "
        f"audio_dir={AUDIO_ROOT}, notes_dir={NOTES_BEE_ROOT})",
        flush=True,
    )
    try:
        server.serve_forever()
    finally:
        server.server_close()
        _cleanup()


def main() -> None:
    parser = argparse.ArgumentParser(
        description="Open-Bee local sync receiver, lossless meeting audio extractor, and optional ASR/LLM pipeline."
    )
    parser.add_argument("--no-pull", action="store_true", help="Skip optional Xcode devicectl iPhone pull; process local chunks only.")
    parser.add_argument("--device-udid", type=str, default=None, help="Optional iPhone UDID for Xcode devicectl pull.")
    parser.add_argument("--date", type=str, default=None, help="Process only YYYY-MM-DD.")
    parser.add_argument("--no-speaker", action="store_true", help="Disable speaker diarization.")
    parser.add_argument("--no-minutes", action="store_true", help="Skip LLM meeting minutes generation.")
    parser.add_argument("--include-unmarked", action="store_true", help="Also stitch & transcribe unmarked everyday chunks (default: marked meetings + voice memos only).")
    parser.add_argument("--asr", type=str, default=DEFAULT_ASR_PROVIDER, choices=["none", "doubao", "openai_whisper"], help=f"ASR backend (default: {DEFAULT_ASR_PROVIDER}).")
    parser.add_argument("--llm", type=str, default=DEFAULT_LLM_PROVIDER, choices=["none", "openai", "agy"], help=f"LLM minutes backend (default: {DEFAULT_LLM_PROVIDER}).")
    parser.add_argument("--llm-model", type=str, default=None, help="Override LLM model name for minutes generation.")
    parser.add_argument("--watch", type=int, default=0, help="Run continuously every N seconds.")
    parser.add_argument("--serve", action="store_true", help="Run local LAN HTTP receiver + mDNS `_beerecorder._tcp` for automatic phone push.")
    parser.add_argument("--port", type=int, default=LAN_SYNC_DEFAULT_PORT, help=f"Port for --serve (default: {LAN_SYNC_DEFAULT_PORT}).")
    args = parser.parse_args()

    if args.serve:
        run_lan_server(
            port=args.port,
            use_speaker=not args.no_speaker,
            generate_minutes=not args.no_minutes,
            asr_provider=args.asr,
            llm_provider=args.llm,
            llm_model=args.llm_model,
        )
    elif args.watch > 0:
        print(f"[watch] 开启常驻同步守护（每 {args.watch}s 处理一次，asr={args.asr}, llm={args.llm}）...", flush=True)
        while True:
            try:
                run_once(
                    do_pull=not args.no_pull,
                    target_date=args.date,
                    use_speaker=not args.no_speaker,
                    generate_minutes=not args.no_minutes,
                    asr_provider=args.asr,
                    llm_provider=args.llm,
                    llm_model=args.llm_model,
                    device_udid=args.device_udid,
                    include_unmarked_sessions=args.include_unmarked,
                )
            except Exception as e:
                print(f"[watch] 本轮异常: {e}", flush=True)
            time.sleep(args.watch)
    else:
        run_once(
            do_pull=not args.no_pull,
            target_date=args.date,
            use_speaker=not args.no_speaker,
            generate_minutes=not args.no_minutes,
            asr_provider=args.asr,
            llm_provider=args.llm,
            llm_model=args.llm_model,
            device_udid=args.device_udid,
            include_unmarked_sessions=args.include_unmarked,
        )


if __name__ == "__main__":
    main()
