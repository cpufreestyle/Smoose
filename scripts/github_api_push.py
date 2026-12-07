#!/usr/bin/env python3
"""通过 GitHub REST API 把本地工作树里若干文件提交到 main。

为什么要走 API 而不是 git push：`github.com` 被 fake-ip 劫持到不可达地址，
`git push` 连不上 443；`api.github.com` 是通的，于是改走 REST 提交路径
（blob → tree → commit → ref）。2026-11-29 第四十五轮起一直在用这条路。
"""
import base64
import json
import subprocess
import sys
import urllib.request

REPO = "cpufreestyle/Smoose"
API = f"https://api.github.com/repos/{REPO}"
ROOT = "/Users/a1-6/AI Shared/repo/Smoose"   # 绝对路径：launchd 上下文里没有 cwd
FILES = [
    "HANDOFF.md", "README.md", "SPEC.md", "Resources/Info.plist", "run_tests.sh", "build.sh", ".gitignore",
    "Sources/App.swift", "Sources/HIDPPProtocol.swift", "Sources/LogitechHIDPP.swift", "Sources/Views.swift",
    "Sources/Model.swift", "Sources/ScrollEngine.swift",
    "Probe/HIDPPOnboardCopyPaste.swift", "Probe/HIDPPOnboardRead.swift", "Probe/HIDPPDeviceDiag.swift",
    "Probe/HIDPPNameProbe.swift", "Probe/HIDPPOnboardProbe.swift",
    "scripts/github_api_push.py", "scripts/ax_dump.swift",
]
# 上一轮清理掉的实验探针：仓库里也要一起删，否则远端仍留着 13 个没人引用的文件。
DELETES = [
    "Probe/AXCursorZoomProbe.swift", "Probe/AXHelpProbe.swift", "Probe/AccelReadProbe.swift",
    "Probe/HIDPPCopyPasteBindProbe.swift", "Probe/HIDPPMacroProbe.swift", "Probe/HIDPPMacroWriteProbe.swift",
    "Probe/HIDPPMiddleButtonTest.swift", "Probe/HIDPPNameRetryProbe.swift",
    "Probe/HIDPPNonIdempotentRoundTrip.swift", "Probe/HIDPPOnboardWriteProbe.swift",
    "Probe/HIDPPReadOnlyProbe.swift", "Probe/HIDPPTiltTest.swift", "Probe/main.swift",
]
MESSAGE = "perf: v1.5.6 —— 产物 strip（−53% Mach-O）+ 关窗释放整个 NSWindow + 清剩余死代码与远端废弃探针"


def token():
    out = subprocess.run(
        ["git", "credential", "fill"],
        input="protocol=https\nhost=github.com\n\n",
        capture_output=True, text=True,
    ).stdout
    for line in out.splitlines():
        if line.startswith("password="):
            return line.split("=", 1)[1].strip()
    raise SystemExit("拿不到 GitHub 凭据")


TOK = token()


def api(method, path, payload=None):
    data = json.dumps(payload).encode() if payload is not None else None
    last = None
    for attempt in range(6):
        req = urllib.request.Request(
            API + path, data=data, method=method,
            headers={
                "Authorization": f"Bearer {TOK}",
                "Accept": "application/vnd.github+json",
                "X-GitHub-Api-Version": "2022-11-28",
                "User-Agent": "smoose-push",
            },
        )
        try:
            with urllib.request.urlopen(req, timeout=60) as r:
                body = r.read()
            return json.loads(body) if body else {}
        except Exception as e:      # 代理会随机断连，重试
            last = e
            print(f"  retry {attempt + 1}/6 {method} {path}: {e}", flush=True)
            import time
            time.sleep(2 + attempt * 2)
    raise SystemExit(f"API 调用失败：{method} {path}: {last}")


ref = api("GET", "/git/ref/heads/main")
base_commit = ref["object"]["sha"]
base = api("GET", f"/git/commits/{base_commit}")
print("remote main =", base_commit[:10], "|", base["message"].splitlines()[0])

blobs = {}
for f in FILES:
    with open(f"{ROOT}/{f}", "rb") as fh:
        raw = fh.read()
    b = api("POST", "/git/blobs", {"content": base64.b64encode(raw).decode(), "encoding": "base64"})
    blobs[f] = b["sha"]
    print("blob", f, b["sha"][:10])

base_tree = base["tree"]["sha"]
tree = api("POST", "/git/trees", {
    "base_tree": base_tree,
    "tree": [{"path": f, "mode": "100644", "type": "blob", "sha": blobs[f]} for f in FILES]
            + [{"path": d, "mode": "100644", "type": "blob", "sha": None} for d in DELETES],
})
print("tree", tree["sha"][:10])

commit = api("POST", "/git/commits", {
    "message": MESSAGE, "tree": tree["sha"], "parents": [base_commit],
})
print("commit", commit["sha"][:10])

api("PATCH", "/git/refs/heads/main", {"sha": commit["sha"], "force": False})
print("PUSHED", commit["sha"])
