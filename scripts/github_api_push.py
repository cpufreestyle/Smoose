#!/usr/bin/env python3
"""通过 GitHub REST API 把本地工作树里若干文件提交到 main。

为什么要走 API 而不是 git push：`github.com` 被 fake-ip 劫持到不可达地址，
`git push` 连不上 443；`api.github.com` 是通的，于是改走 REST 提交路径
（blob → tree → commit → ref）。2026-11-29 第四十五轮起一直在用这条路。
"""
import base64
import json
import os
import subprocess
import sys
import urllib.request

REPO = "cpufreestyle/Smoose"
API = f"https://api.github.com/repos/{REPO}"
ROOT = "/Users/a1-6/AI Shared/repo/Smoose"   # 绝对路径：launchd 上下文里没有 cwd
# 清单自动生成：Sources / Tests / scripts 全量 + 关键配置与文档。
# 手写清单漏过文件（见 SPEC §68.6），所以这里改成 glob；下面 STILL_MISSING 自检兜底。
def _glob(prefix, suffixes):
    out = []
    for name in sorted(os.listdir(f"{ROOT}/{prefix}")):
        if name.endswith(suffixes):
            out.append(f"{prefix}/{name}")
    return out


FILES = [
    "HANDOFF.md", "README.md", "SPEC.md", "run_tests.sh", "build.sh", ".gitignore",
    "Resources/Info.plist", "Resources/AppIcon.icns",
] + _glob("Sources", (".swift", ".c", ".h")) + _glob("Tests", (".swift",)) \
    + _glob("scripts", (".sh", ".py")) + _glob("Probe", (".swift",))

DELETES = [
    "Probe/AXCursorZoomProbe.swift", "Probe/AXHelpProbe.swift", "Probe/AccelReadProbe.swift",
    "Probe/HIDPPCopyPasteBindProbe.swift", "Probe/HIDPPMacroProbe.swift", "Probe/HIDPPMacroWriteProbe.swift",
    "Probe/HIDPPMiddleButtonTest.swift", "Probe/HIDPPNameRetryProbe.swift",
    "Probe/HIDPPNonIdempotentRoundTrip.swift", "Probe/HIDPPOnboardWriteProbe.swift",
    "Probe/HIDPPReadOnlyProbe.swift", "Probe/HIDPPTiltTest.swift", "Probe/main.swift",
]
MESSAGE = "fix: v1.5.7 —— 修复指针 event client 提前 dealloc 导致的 os_unfair_lock 崩溃；推送清单改自动生成 + 漂移自检"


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

# ── 自检：本地改了、远端没有、又不在 FILES 里的文件 ────────────────────────────
# 手写 FILES 清单一定会漏（第六十轮就漏了 Sources/PointerController.swift 和 build.sh，
# 结果「照仓库克隆构建的 App」和「线上安装包」根本不是一份代码）。
# 这里把远端 tree 的 blob hash 与本地 git-hash-object 逐个比，差异一律打印出来。
def local_blob_sha(path):
    with open(f"{ROOT}/{path}", "rb") as fh:
        raw = fh.read()
    import hashlib
    return hashlib.sha1(b"blob %d\0" % len(raw) + raw).hexdigest()


SKIP_DIRS = {".git", "build", "dist", "logs", "work", ".build", ".scratch",
             ".tmp_check", ".tmp_verify", ".qoder-input-images", "backups"}
tree_entries = api("GET", f"/git/trees/{base['tree']['sha']}?recursive=True")["tree"]
remote = {t["path"]: t["sha"] for t in tree_entries if t["type"] == "blob"}
drift = []
for dirpath, dirnames, filenames in os.walk(ROOT):
    dirnames[:] = [d for d in dirnames if d not in SKIP_DIRS]
    for fn in filenames:
        rel = os.path.relpath(os.path.join(dirpath, fn), ROOT)
        if rel not in remote or rel in FILES or rel.endswith(".DS_Store"):
            continue
        try:
            if local_blob_sha(rel) != remote[rel]:
                drift.append(rel)
        except OSError:
            pass
if drift:
    print("⚠️ 以下文件远端有、本地已改，但**不在 FILES 清单里** —— 本次提交不会带上它们：")
    for d in sorted(drift):
        print("    ", d)
else:
    print("✓ 自检：没有「本地已改但未列入 FILES」的远端文件")

blobs = {}
for f in FILES:
    with open(f"{ROOT}/{f}", "rb") as fh:
        raw = fh.read()
    b = api("POST", "/git/blobs", {"content": base64.b64encode(raw).decode(), "encoding": "base64"})
    blobs[f] = b["sha"]
    print("blob", f, b["sha"][:10])

base_tree = base["tree"]["sha"]
# 只删远端**确实存在**的路径：对不存在的路径发 sha:null，GitHub 会整个 tree 报 422
# （2026-12-07 就栽过一次 —— 上一轮已删掉的 13 个探针又被列进 DELETES）。
active_deletes = [d for d in DELETES if d in remote]
skipped = [d for d in DELETES if d not in remote]
if skipped:
    print(f"  （跳过 {len(skipped)} 个远端已不存在的删除项）")
tree = api("POST", "/git/trees", {
    "base_tree": base_tree,
    "tree": [{"path": f, "mode": "100644", "type": "blob", "sha": blobs[f]} for f in FILES]
            + [{"path": d, "mode": "100644", "type": "blob", "sha": None} for d in active_deletes],
})
print("tree", tree["sha"][:10])

commit = api("POST", "/git/commits", {
    "message": MESSAGE, "tree": tree["sha"], "parents": [base_commit],
})
print("commit", commit["sha"][:10])

api("PATCH", "/git/refs/heads/main", {"sha": commit["sha"], "force": False})
print("PUSHED", commit["sha"])
