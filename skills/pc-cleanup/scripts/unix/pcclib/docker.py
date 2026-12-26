"""Docker 用量：只用唯讀查詢，只連本機的 unix socket；沒有啟動時不去喚醒它。"""
from __future__ import annotations

import os
import stat

from .common import IS_LINUX, env_path
from .ctx import Ctx


def endpoint(ctx: Ctx) -> str:
    """目前設定的 Docker 位置。查 context 不會連到 Docker，也不讀 ~/.docker/config.json（裡面可能有登入資訊）。"""
    host = os.environ.get("DOCKER_HOST", "")
    if host:
        return host
    r = ctx.runner.run(["docker", "context", "inspect", "--format", "{{.Endpoints.docker.Host}}"], timeout=10)
    return r.out.strip() if r.ok else ""


def docker_usage(ctx: Ctx) -> tuple[str, list[dict]]:
    """回傳（狀態, 用量）。狀態：ok、not-installed、not-run（沒啟動）、remote（設定到別台電腦，不查）、no-result。"""
    if not ctx.runner.find("docker"):
        return "not-installed", []
    host = endpoint(ctx) or "unix:///var/run/docker.sock"
    if not host.startswith("unix:///"):
        return "remote", []  # tcp、ssh 會連網路
    sock = host[len("unix://"):]
    try:
        if not stat.S_ISSOCK(os.stat(sock).st_mode):
            return "not-run", []
    except OSError:
        return "not-run", []
    # /run/docker.sock 可能由 systemd 監聽，連上去會把停著的 Docker 服務叫起來；看不到 dockerd 就不連
    if IS_LINUX and os.path.realpath(sock) == "/run/docker.sock" and not any(p.name == "dockerd" for p in ctx.procs):
        return "not-run", []
    r = ctx.runner.run(["docker", "--host", host, "system", "df", "--format", "{{.Type}}\t{{.Size}}\t{{.Reclaimable}}"], timeout=60,
                       env={"DOCKER_CONTEXT": "", "HOME": env_path("HOME") or ctx.home})
    if not r.ok:
        return "no-result", []
    rows = [x.split("\t") for x in r.out.strip().split("\n")]
    return "ok", [{"Type": x[0], "Size": x[1], "Reclaimable": x[2]} for x in rows if len(x) == 3]
