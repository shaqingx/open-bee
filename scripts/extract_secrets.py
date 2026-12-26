#!/usr/bin/env python3
"""Extract Bee wearable device secrets (`device_secrets.json`) from a Bluetooth HCI snoop capture.

Supports:
  - Android `adb bugreport` `.zip` archives (auto-discovers `btsnoop_hci.log*` inside)
  - Raw BTSnoop / PacketLogger capture files (`.log`, `.btsnoop`, `.cfa`, `.pklg`)

How it works:
  During a fresh pairing in the official Bee app, the phone sends a `SetEncryptionKey`
  BLE control command (opcode `0xC018`, little-endian `18 c0`) followed by a 108-byte
  `SKV1` payload:
      bytes [0:4]   = b"SKV1"
      bytes [4:12]  = 8-byte device ID (two LE uint32 words)
      bytes [12:28] = 16-byte AES-128-CTR audio decryption key
      bytes [28:108]= 80-byte sealed token trailer

  This script searches for that exact `18 c0 53 4b 56 31` sequence, validates the payload,
  and writes `device_secrets.json` (mode 0600) for use with Open-Bee apps and server.

Usage:
  python3 scripts/extract_secrets.py bugreport.zip
  python3 scripts/extract_secrets.py btsnoop_hci.log -o device_secrets.json
  python3 scripts/extract_secrets.py bugreport.zip --print
"""

from __future__ import annotations

import argparse
import json
import os
import struct
import sys
import zipfile
from pathlib import Path

MARKER = b"\x18\xc0SKV1"  # opcode 0xC018 (LE) + magic "SKV1"
TOKEN_LEN = 108
BTSNOOP_MAGIC = b"btsnoop\x00"


def decode_skv1_token(token: bytes) -> dict[str, str]:
    if len(token) != TOKEN_LEN or not token.startswith(b"SKV1"):
        raise ValueError("Invalid SKV1 token length or magic")
    lo, hi = struct.unpack("<II", token[4:12])
    device_id_hex = f"{hi:08X}{lo:08X}"
    aes_ctr_key_hex = token[12:28].hex()
    return {
        "device_id_hex": device_id_hex,
        "sealed_token_hex": token.hex(),
        "aes_ctr_key_hex": aes_ctr_key_hex,
    }


def _scan_raw_bytes(data: bytes) -> list[bytes]:
    """Finds all 108-byte SKV1 payloads preceded by opcode 0xC018 (LE) in a byte stream."""
    found: list[bytes] = []
    pos = 0
    while True:
        idx = data.find(MARKER, pos)
        if idx < 0:
            break
        tok_start = idx + 2
        tok_end = tok_start + TOKEN_LEN
        if tok_end <= len(data):
            candidate = data[tok_start:tok_end]
            # Basic sanity: device_id and key should not be all zeros
            if candidate[4:12] != b"\x00" * 8 and candidate[12:28] != b"\x00" * 16:
                found.append(candidate)
        pos = idx + 2
    return found


def _scan_btsnoop_records(data: bytes) -> list[bytes]:
    """Parses BTSnoop v1 records and reassembles L2CAP ACL fragments before scanning."""
    if not data.startswith(BTSNOOP_MAGIC) or len(data) < 16:
        return _scan_raw_bytes(data)

    # First check contiguous writes directly (works for ATT MTU >= 113 bytes)
    direct = _scan_raw_bytes(data)
    if direct:
        return direct

    # Fallback: reassemble fragmented BLE ACL packets (handles smaller ATT MTUs)
    version, datalink = struct.unpack(">II", data[8:16])
    if version != 1:
        return []

    offset = 16
    l2cap_buffers: dict[int, bytearray] = {}
    reassembled_payloads: list[bytes] = []

    while offset + 24 <= len(data):
        orig_len, incl_len, flags, drops, ts_us = struct.unpack(">IIIIQ", data[offset : offset + 24])
        offset += 24
        if offset + incl_len > len(data):
            break
        pkt = data[offset : offset + incl_len]
        offset += incl_len

        # HCI H4 (datalink 1002): first byte 0x02 indicates ACL data packet
        if datalink == 1002 and len(pkt) >= 5 and pkt[0] == 0x02:
            acl = pkt[1:]
        elif datalink == 1001 and len(pkt) >= 4:
            acl = pkt
        else:
            continue

        handle_flags, acl_len = struct.unpack("<HH", acl[:4])
        conn_handle = handle_flags & 0x0FFF
        pb_flag = (handle_flags >> 12) & 0x03
        acl_payload = acl[4 : 4 + acl_len]

        if pb_flag in (0x00, 0x02):  # Start of L2CAP PDU
            if len(acl_payload) >= 4:
                l2cap_len, cid = struct.unpack("<HH", acl_payload[:4])
                if cid == 0x0004:  # ATT channel
                    buf = bytearray(acl_payload[4:])
                    if len(buf) >= l2cap_len:
                        reassembled_payloads.append(bytes(buf[:l2cap_len]))
                    else:
                        l2cap_buffers[conn_handle] = buf
        elif pb_flag == 0x01 and conn_handle in l2cap_buffers:  # Continuation fragment
            l2cap_buffers[conn_handle].extend(acl_payload)
            if len(l2cap_buffers[conn_handle]) >= TOKEN_LEN + 8:
                reassembled_payloads.append(bytes(l2cap_buffers[conn_handle]))

    for buf in l2cap_buffers.values():
        reassembled_payloads.append(bytes(buf))

    found: list[bytes] = []
    for pdu in reassembled_payloads:
        found.extend(_scan_raw_bytes(pdu))
    return found


def extract_from_path(input_path: Path) -> list[dict[str, str]]:
    tokens: list[bytes] = []

    if zipfile.is_zipfile(input_path):
        with zipfile.ZipFile(input_path, "r") as zf:
            candidates = [
                name for name in zf.namelist()
                if any(k in name.lower() for k in ("btsnoop", "hci", ".cfa", ".pklg"))
                and not name.endswith("/")
            ]
            # Sort so newer/primary logs appear last (preferred when deduplicating)
            candidates.sort(key=lambda n: (n.endswith(".last") or ".old" in n, n), reverse=True)
            for name in candidates:
                raw = zf.read(name)
                tokens.extend(_scan_btsnoop_records(raw))
    else:
        raw = input_path.read_bytes()
        tokens.extend(_scan_btsnoop_records(raw))

    # Deduplicate preserving order (last occurrence is typically the latest re-pairing)
    unique_tokens: list[bytes] = []
    seen: set[bytes] = set()
    for tok in tokens:
        if tok not in seen:
            seen.add(tok)
            unique_tokens.append(tok)

    return [decode_skv1_token(tok) for tok in unique_tokens]


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Extract Bee device_secrets.json from an Android bugreport.zip or BTSnoop HCI log."
    )
    parser.add_argument(
        "input_file",
        type=Path,
        help="Path to Android bugreport.zip or raw btsnoop_hci.log / PacketLogger file.",
    )
    parser.add_argument(
        "-o", "--output",
        type=Path,
        default=Path("device_secrets.json"),
        help="Output path for device_secrets.json (default: ./device_secrets.json).",
    )
    parser.add_argument(
        "--print",
        action="store_true",
        dest="print_json",
        help="Also print the extracted JSON to stdout so you can paste it directly into the mobile app.",
    )
    parser.add_argument(
        "--index",
        type=int,
        default=-1,
        help="Which match to export when multiple keys exist (default: -1, the latest capture).",
    )
    args = parser.parse_args()

    if not args.input_file.exists():
        print(f"Error: file not found: {args.input_file}", file=sys.stderr)
        return 1

    matches = extract_from_path(args.input_file)
    if not matches:
        print(
            "Error: No SetEncryptionKey (0xC018 + SKV1) packet found in this capture.\n"
            "Make sure Bluetooth HCI snoop logging was enabled BEFORE forgetting the device\n"
            "in OS Bluetooth settings and performing a fresh re-pair in the official Bee app.",
            file=sys.stderr,
        )
        return 2

    if len(matches) > 1:
        print(f"Found {len(matches)} distinct SKV1 pairing tokens; using match index {args.index}.", file=sys.stderr)

    chosen = matches[args.index]
    payload = json.dumps(chosen, indent=2) + "\n"

    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(payload, encoding="utf-8")
    try:
        os.chmod(args.output, 0o600)
    except OSError:
        pass

    print(f"Saved device secrets to: {args.output.resolve()}")
    print(f"Device ID: {chosen['device_id_hex']}")
    if args.print_json:
        print("\n--- Copy below JSON into the Open-Bee mobile app ---")
        print(payload.strip())
        print("----------------------------------------------------")
    else:
        print("Tip: Re-run with `--print` or open the file to copy/import into the iOS or Android app.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
