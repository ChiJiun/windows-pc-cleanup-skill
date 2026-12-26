"""中英文訊息。語言依序看：--lang、環境變數 PCC_LANG、工作階段 baseline.json、系統語言。"""
from __future__ import annotations

import json
import os
import subprocess
import sys

LANGS = ("zh-TW", "en")
_lang = "en"


def set_lang(lang: str) -> None:
    global _lang
    _lang = lang


def get_lang() -> str:
    return _lang


def msg(zh: str, en: str) -> str:
    """依目前語言回傳中文或英文。"""
    return en if _lang == "en" else zh


def _system_lang() -> str:
    value = os.environ.get("LC_ALL") or os.environ.get("LC_MESSAGES") or os.environ.get("LANG") or ""
    if sys.platform == "darwin" and not value.lower().startswith("zh"):
        # macOS 的介面語言不在環境變數裡；defaults read 只讀取
        try:
            out = subprocess.run(
                ["/usr/bin/defaults", "read", "-g", "AppleLanguages"],
                stdin=subprocess.DEVNULL, capture_output=True, timeout=5, check=False,
            ).stdout.decode("utf-8", "replace")
            first = [x.strip(' ",') for x in out.splitlines() if x.strip(' "(),')]
            value = first[0] if first else value
        except (OSError, subprocess.SubprocessError):
            pass
    return "zh-TW" if value.lower().startswith("zh") else "en"


def detect(arg: str | None, session_dir: str | None) -> str:
    if arg in LANGS:
        return arg
    env = os.environ.get("PCC_LANG")
    if env in LANGS:
        return env
    if session_dir:
        try:
            with open(os.path.join(session_dir, "baseline.json"), encoding="utf-8") as f:
                lang = json.load(f).get("lang")
            if lang in LANGS:
                return lang
        except (OSError, ValueError, AttributeError):
            pass
    return _system_lang()
