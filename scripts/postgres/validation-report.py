#!/usr/bin/env python3
"""Check the saved v1 comparison report before irreversible preparation.

The digest encoding is the importer's deterministic ETF v2 over its normalized
JSON report. This is read-only; it neither repeats nor replaces comparisons.
"""
import hashlib
import json
import struct
import sys

CHECKS = set("""catalog source_facts accounts organizations authority auth_sessions
subscriptions stream_positions stream_heads receipts feeds delivery_acks ordinary_messages
ordinary_recipients ordinary_conversations shared_messages shared_conversations uploads
large_text ordinary_entry_uploads shared_entry_uploads ordinary_file_facts
ordinary_availability shared_reader_facts ordinary_message_uploads shared_message_uploads""".split())


def etf(value):
    if value is None or type(value) is bool:
        atom = {None: b"nil", True: b"true", False: b"false"}[value]
        return b"w" + bytes([len(atom)]) + atom
    if type(value) is int:
        if 0 <= value <= 255:
            return b"a" + bytes([value])
        if -(2**31) <= value < 2**31:
            return b"b" + struct.pack(">i", value)
        magnitude = abs(value).to_bytes((abs(value).bit_length() + 7) // 8, "little")
        return b"n" + bytes([len(magnitude), int(value < 0)]) + magnitude
    if isinstance(value, str):
        data = value.encode("utf-8")
        return b"m" + struct.pack(">I", len(data)) + data
    if isinstance(value, list):
        if not value:
            return b"j"
        if len(value) <= 65535 and all(type(v) is int and 0 <= v <= 255 for v in value):
            return b"k" + struct.pack(">H", len(value)) + bytes(value)
        return b"l" + struct.pack(">I", len(value)) + b"".join(map(etf, value)) + b"j"
    if isinstance(value, dict) and all(isinstance(k, str) for k in value):
        return b"t" + struct.pack(">I", len(value)) + b"".join(
            etf(k) + etf(value[k]) for k in sorted(value, key=lambda k: k.encode("utf-8")))
    raise ValueError("unsupported validation report value")


def digest(report):
    return hashlib.sha256(b"\x83" + etf(report)).hexdigest()


def verify(value):
    report = value["report"]
    assert report["report_version"] == 1 and report["scope"] == "staged_import_comparisons"
    assert type(report["schema_version"]) is int and report["schema_version"] >= 6
    assert report["identity"] == {k: value[k] for k in
                                  ("contract_version", "import_id", "source_sha256", "schema_sha256")}
    assert set(report["comparisons"]) == CHECKS
    assert all(isinstance(v, dict) and v for v in report["comparisons"].values())
    assert report["material"] == {k: value["material"][k] for k in ("manifest_sha256", "files")}
    assert digest(report) == value["validation_sha256"]


if __name__ == "__main__":
    try:
        with open(sys.argv[1]) as stream:
            verify(json.load(stream))
    except (OSError, ValueError, KeyError, TypeError, AssertionError):
        sys.exit("harklight-postgres: saved validation comparison report is inconsistent or incomplete")
