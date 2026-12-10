#!/usr/bin/env python3
"""自动生成/更新 Feather、SideStore、AltStore 兼容的软件源 altstore-source.json。"""
from __future__ import annotations

import argparse
import json
import os
from datetime import datetime, timezone
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SOURCE_FILE = ROOT / "altstore-source.json"

REPO_OWNER = "xiagaogaozi"
REPO_NAME = "NovelAGY"
RAW_BASE = f"https://raw.githubusercontent.com/{REPO_OWNER}/{REPO_NAME}/main"
SOURCE_URL = f"{RAW_BASE}/altstore-source.json"
ICON_URL = f"{RAW_BASE}/assets/app-icon.png"


def _clean_version(tag: str) -> str:
    v = (tag or "").strip()
    return v[1:] if v.lower().startswith("v") else v


def _default_source() -> dict:
    return {
        "name": "NovelAGY Official Source",
        "subtitle": "Antigravity 手机伴侣 · 小说创作 / 有声听书 / IGS Galgame 模式",
        "description": "NovelAGY 官方自动更新软件源，支持 Feather、SideStore、AltStore、ESign 手机端一键覆盖升级。",
        "iconURL": ICON_URL,
        "website": f"https://github.com/{REPO_OWNER}/{REPO_NAME}",
        "tintColor": "#3B82F6",
        "featuredApps": ["com.novelagy.NovelAGY"],
        "apps": [
            {
                "name": "NovelAGY",
                "bundleIdentifier": "com.novelagy.NovelAGY",
                "developerName": "xiagaogaozi",
                "subtitle": "Antigravity 远程小说创作、听书与 IGS 舞台伴侣",
                "localizedDescription": (
                    "NovelAGY 是 Antigravity 的 iOS 伴侣客户端，支持远程控制本机/VPS Antigravity 创作小说、"
                    "本地 TXT/EPUB 导入与仿真翻页阅读、在线/离线 AI 语音朗读，以及原版 Immersive Galgame System（IGS）沉浸式舞台模式。"
                ),
                "iconURL": ICON_URL,
                "tintColor": "#3B82F6",
                "category": "books",
                "screenshots": [],
                "versions": [],
                "appPermissions": {
                    "entitlements": [],
                    "privacy": {
                        "NSCameraUsageDescription": "用于扫描主机端 NovelAGY 配对二维码",
                        "NSLocalNetworkUsageDescription": "用于连接局域网主机端的 NovelAGY 与 Antigravity 服务",
                        "NSPhotoLibraryUsageDescription": "用于发送参考图片或导入角色卡",
                        "NSLocationAlwaysAndWhenInUseUsageDescription": "可选防杀后台保活，用于在锁屏与后台同步写作进度",
                    },
                },
            }
        ],
        "news": [],
        "sourceURL": SOURCE_URL,
    }


def upsert_version(
    *,
    tag: str,
    ipa_size: int,
    notes: str = "",
    date_iso: str = "",
    min_os: str = "16.0",
) -> dict:
    data = json.loads(SOURCE_FILE.read_text(encoding="utf-8")) if SOURCE_FILE.is_file() else _default_source()
    app = data["apps"][0]
    ver = _clean_version(tag)
    norm_tag = tag if tag.startswith("v") else f"v{ver}"
    pub_date = date_iso.strip() or datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    download_url = f"https://github.com/{REPO_OWNER}/{REPO_NAME}/releases/download/{norm_tag}/NovelAGY-unsigned.ipa"
    desc = (notes or "").strip() or f"NovelAGY {norm_tag} 更新发布。"

    entry = {
        "version": ver,
        "buildVersion": "1",
        "date": pub_date,
        "localizedDescription": desc,
        "downloadURL": download_url,
        "size": int(ipa_size),
        "minOSVersion": min_os,
    }

    versions: list[dict] = [v for v in app.get("versions", []) if v.get("version") != ver]
    versions.insert(0, entry)
    app["versions"] = versions[:30]

    # 同时保留顶层最新字段，兼容 AltStore / ESign / 旧版解析器
    icon_with_ver = f"{ICON_URL}?v={ver}"
    data["iconURL"] = icon_with_ver
    app["iconURL"] = icon_with_ver
    app["version"] = ver
    app["versionDate"] = pub_date
    app["versionDescription"] = desc
    app["downloadURL"] = download_url
    app["size"] = int(ipa_size)

    SOURCE_FILE.write_text(json.dumps(data, ensure_ascii=False, indent=2) + "\n", encoding="utf-8", newline="\n")
    return data


def main() -> None:
    parser = argparse.ArgumentParser(description="更新 altstore-source.json")
    parser.add_argument("--tag", required=True, help="Release tag，例如 v1.3.1")
    parser.add_argument("--ipa", default="", help="本地 IPA 文件路径（用于读取精确字节大小）")
    parser.add_argument("--size", type=int, default=0, help="手动指定 IPA 字节大小")
    parser.add_argument("--notes", default="", help="版本更新日志")
    parser.add_argument("--date", default="", help="ISO8601 发布时间")
    args = parser.parse_args()

    size = args.size
    if not size and args.ipa and os.path.isfile(args.ipa):
        size = os.path.getsize(args.ipa)
    if size <= 0:
        raise SystemExit("必须提供有效的 --ipa 文件或 --size 字节数")

    upsert_version(tag=args.tag, ipa_size=size, notes=args.notes, date_iso=args.date)
    print(f"Updated {SOURCE_FILE} with {args.tag} ({size} bytes)")


if __name__ == "__main__":
    main()
