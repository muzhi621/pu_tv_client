"""Generate contract golden fixtures from cloud/schema.py for Rust parity tests."""
from __future__ import annotations

import json
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
CLOUD = ROOT / "pure_live_tv_cloud"
sys.path.insert(0, str(CLOUD / "cloud"))
import schema  # noqa: E402

FIXTURES = Path(__file__).resolve().parents[1] / "crates" / "contract" / "tests" / "fixtures"
FIXTURES.mkdir(parents=True, exist_ok=True)


def write(name: str, value: object) -> None:
    (FIXTURES / name).write_text(
        json.dumps(value, ensure_ascii=False, indent=2, sort_keys=True) + "\n",
        encoding="utf-8",
    )
    print("wrote", name)


seed = json.loads((CLOUD / "config" / "seed.json").read_text(encoding="utf-8"))
seed_doc, warnings = schema.normalize_document(seed)
assert not warnings, warnings
write("seed_input.json", seed)
write("seed_normalized.json", seed_doc["sections"])

vectors = {
    "iptv_channels": {
        "schemaVersion": 1,
        "sections": {
            "iptv": {
                "channels": [
                    {"name": "CCTV1", "url": "http://live.example.com/1.m3u8", "group": "央视"},
                    {"name": "dup", "url": "http://live.example.com/1.m3u8"},
                    {"name": "bad", "url": "javascript:alert(1)"},
                    {"name": "rtmp", "url": "rtmp://live.example.com/a"},
                ]
            }
        },
    },
    "update_expiring": {
        "schemaVersion": 1,
        "sections": {
            "update": {
                "version": "3.0.43",
                "downloads": {
                    "arm64-v8a": "https://release-assets.githubusercontent.com/a?se=123",
                    "armeabi-v7a": "https://cdn.example.com/SUTV-v7a.apk",
                },
            }
        },
    },
    "pan_mirror": {
        "schemaVersion": 1,
        "sections": {
            "pan": {
                "managed": False,
                "prefsFile": "NewWxovFw_preferences.xml",
                "entries": [
                    {"key": "wx_uc_cookie", "value": "sid=uc"},
                    {"key": "wx_quark_cookie", "value": "__pus"},
                    {"key": "wx_guazi_token", "value": "t=1"},
                ],
            }
        },
    },
    "vod_health": {
        "schemaVersion": 1,
        "sections": {
            "vod": {
                "sourceIds": ["vs_0123abcd", "vs_bad", "vs_0123abcd"],
                "defaultSiteId": "site:1",
                "sites": [
                    {
                        "id": "site:1",
                        "sourceId": "vs_0123abcd",
                        "name": "A",
                        "api": "https://a",
                        "type": 0,
                        "searchable": 1,
                        "quickSearch": 0,
                        "health": "down",
                        "failCount": 2,
                    }
                ],
            }
        },
    },
}

for name, raw in vectors.items():
    write(f"{name}_input.json", raw)
    doc, _ = schema.normalize_document(raw)
    write(f"{name}_normalized.json", doc["sections"])

# Expansion golden for pan (uses JS-equivalent expandPan from schema.py)
pan_doc, _ = schema.normalize_document(vectors["pan_mirror"])
pan_expanded = schema.expand_pan(pan_doc["sections"])
write("pan_mirror_expanded.json", pan_expanded["pan"])
