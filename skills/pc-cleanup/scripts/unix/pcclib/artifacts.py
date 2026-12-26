"""辨識開發產物：node_modules、Rust target、venv 等可以重新產生的資料夾。

只看名稱、同層的檔名與它自己第一層的檔名，不讀檔案內容。scan-dev-artifacts 用它列出項目，trash 用它判斷能不能處理。
"""
from __future__ import annotations

import fnmatch

from .i18n import msg

LOCKFILES = ("package-lock.json", "npm-shrinkwrap.json", "yarn.lock", "pnpm-lock.yaml", "bun.lock", "bun.lockb")


def rules():
    """（資料夾名稱, 同層要有的檔案, 種類, 風險, 做法, 顯示名稱）。同層檔案是空的時候只看名稱。"""
    def rebuild(cmd: str) -> str:
        return msg(f"用 trash 移到垃圾桶；之後用 {cmd} 重新產生", f"move it with trash; regenerate with {cmd}")
    return [
        ("node_modules", ("package.json",), "node-modules", "B", rebuild("npm ci / pnpm install / yarn install"), "node_modules"),
        ("target", ("Cargo.toml",), "rust-target", "A", msg("在專案執行 cargo clean", "run cargo clean in the project"), "Rust target"),
        ("target", ("pom.xml", "build.sbt"), "project-artifact", "B", rebuild("mvn package / sbt compile"), "Maven／sbt target"),
        ("__pycache__", (), "python-cache", "A", rebuild("python"), "__pycache__"),
        (".pytest_cache", (), "python-cache", "A", rebuild("pytest"), ".pytest_cache"),
        (".mypy_cache", (), "python-cache", "A", rebuild("mypy"), ".mypy_cache"),
        (".ruff_cache", (), "python-cache", "A", rebuild("ruff"), ".ruff_cache"),
        (".tox", ("tox.ini", "pyproject.toml", "setup.cfg"), "project-artifact", "B", rebuild("tox"), ".tox"),
        (".next", ("package.json",), "web-build", "A", rebuild("npm run build"), ".next"),
        (".nuxt", ("package.json",), "web-build", "A", rebuild("npm run build"), ".nuxt"),
        (".turbo", ("package.json",), "web-build", "A", rebuild("npm run build"), ".turbo"),
        (".svelte-kit", ("package.json",), "web-build", "B", rebuild("npm run build"), ".svelte-kit"),
        (".angular", ("package.json",), "web-build", "B", rebuild("npm run build"), ".angular"),
        (".parcel-cache", ("package.json",), "web-build", "B", rebuild("npm run build"), ".parcel-cache"),
        (".gradle", ("build.gradle", "build.gradle.kts", "settings.gradle", "settings.gradle.kts"), "gradle", "A", rebuild("gradle build"), ".gradle"),
        ("build", ("build.gradle", "build.gradle.kts", "CMakeLists.txt", "pubspec.yaml", "setup.py", "pyproject.toml", "package.json", "meson.build"), "build-output", "B",
         rebuild(msg("專案的建置指令", "the project's build command")), "build"),
        ("dist", ("package.json", "setup.py", "pyproject.toml"), "build-output", "B", rebuild(msg("專案的建置指令", "the project's build command")), "dist"),
        ("bin", ("*.csproj", "*.fsproj", "*.vbproj"), "project-artifact", "B", rebuild("dotnet build"), ".NET bin"),
        ("obj", ("*.csproj", "*.fsproj", "*.vbproj"), "project-artifact", "B", rebuild("dotnet build"), ".NET obj"),
        (".dart_tool", ("pubspec.yaml",), "project-artifact", "B", rebuild("dart pub get"), ".dart_tool"),
        ("vendor", ("composer.json",), "project-artifact", "B", rebuild("composer install"), "PHP vendor"),
        ("Pods", ("Podfile",), "project-artifact", "B", rebuild("pod install"), "CocoaPods"),
        (".build", ("Package.swift",), "project-artifact", "B", rebuild("swift build"), "SwiftPM .build"),
        ("Library", ("ProjectSettings",), "project-artifact", "B", rebuild("Unity"), "Unity Library"),
        (".terraform", (), "project-artifact", "B", rebuild("terraform init"), ".terraform"),
        (".zig-cache", ("build.zig",), "project-artifact", "B", rebuild("zig build"), ".zig-cache"),
    ]


def match(name: str, siblings: set[str], children: set[str], table) -> tuple | None:
    """依名稱與同層檔案判斷這個資料夾是不是產物。children 是它自己第一層的名稱。"""
    if "pyvenv.cfg" in children:
        return ("python-venv", "B", msg("先在環境裡執行 pip freeze > requirements.txt 留下清單，再用 trash；之後用 python3 -m venv 重建",
                                        "save the list first with pip freeze > requirements.txt, then use trash; rebuild with python3 -m venv"), "Python venv")
    for n, need, kind, risk, method, label in table:
        if n == name and (not need or any(fnmatch.filter(siblings, x) for x in need)):
            if kind == "node-modules":
                risk = "A" if any(x in siblings for x in LOCKFILES) else "B"
            return kind, risk, method, label
    if name == "target" and (".rustc_info.json" in children or "CACHEDIR.TAG" in children):
        return "rust-target", "A", msg("在專案執行 cargo clean", "run cargo clean in the project"), "Rust target"
    if "CACHEDIR.TAG" in children:
        return ("tagged-cache", "B", msg("CACHEDIR.TAG 表示可以重新產生，但可能由多個專案共用；先確認是哪個工具在用", "CACHEDIR.TAG means it can be regenerated, but several projects may share it; check which tool uses it"),
                "CACHEDIR.TAG")
    return None
