#!/usr/bin/env python3
"""Debrief 录音流水线核心（菜单栏 App 和终端共用）。

  debrief.py import --volume /Volumes/NO\\ NAME [--cleanup-days 7]
  debrief.py list
  debrief.py run --group 20261201_145658 --asr feishu|local --engine codex|cursor|local|none
                --template meeting [--note ...] [--folder-token ...] ...

所有输出均为 JSON；run 逐行输出进度事件（JSON Lines）。
数据目录：$DEBRIEF_HOME（默认 ~/Debrief；旧版的 ~/Mini2S 会在首次运行时自动改名过来）
  recordings/<设备文件夹>/<片段>.wav   从设备导入的原始录音
  jobs/<group_id>/                       合并音频、逐字稿、整理结果、job.json
  templates/                             用户自定义模板（同名覆盖内置）
"""
import argparse, contextlib, datetime as dt, fcntl, hashlib, json, os, re, shutil, signal, struct
import subprocess, sys, tempfile, time
import urllib.error, urllib.request
from pathlib import Path

HERE = Path(__file__).resolve().parent
LEGACY_HOME = Path.home() / "Mini2S"  # 改名前的数据目录
HOME = Path(os.environ.get("DEBRIEF_HOME") or os.environ.get("MINI2S_HOME") or Path.home() / "Debrief")
REC, JOBS, USER_TPL = HOME / "recordings", HOME / "jobs", HOME / "templates"
STATE = HOME / "state.json"
GAP_SECONDS = 10 * 60  # 同一次开机内，间隔不超过 10 分钟的片段视为同一场录音
SESSION_RE = re.compile(r"^TX_MIC\d+_\d{8}_\d{6}$")
SEG_RE = re.compile(r"^TX(\d+)_MIC(\d+)_(\d{8})_(\d{6})(?:_(\w+))?\.wav$", re.I)

def login_shell_path():
    """菜单栏 App 拿到的 PATH 很短，用 nvm、volta、pnpm 等装的命令行工具会找不到。
    向用户的登录 shell 要一次完整的 PATH，缓存一天。"""
    cache = HOME / "cache" / "shell_path.txt"
    try:
        if time.time() - cache.stat().st_mtime < 86400:
            return cache.read_text().strip()
    except OSError:
        pass
    shell = os.environ.get("SHELL") or "/bin/zsh"
    try:
        r = subprocess.run([shell, "-lic", 'printf "__DEBRIEF_PATH__%s" "$PATH"'], text=True,
                           capture_output=True, timeout=5, stdin=subprocess.DEVNULL)
        path = r.stdout.rsplit("__DEBRIEF_PATH__", 1)[1].strip() if "__DEBRIEF_PATH__" in r.stdout else ""
    except Exception:
        path = ""
    if path:
        with contextlib.suppress(OSError):
            cache.parent.mkdir(parents=True, exist_ok=True)
            cache.write_text(path)
    return path


_paths = [str(Path.home() / ".local/bin"), "/opt/homebrew/bin", "/usr/local/bin",
          os.environ.get("PATH", "/usr/bin:/bin"), login_shell_path()]
os.environ["PATH"] = ":".join(dict.fromkeys(p for part in _paths for p in part.split(":") if p))

COMMON_RULES = """通用规则：
1. 只依据逐字稿写，不编造；逐字稿里没有的写“未提及”或“未明确”，不要用常识补全。
2. 逐字稿是语音识别的结果：明显的同音错字、术语错字按上下文改正；人名、公司名、数字拿不准时保留原样，标注（存疑）。同一个人名被识别成几种写法时，统一成最可能的那个。
3. 说话人标注可能不准（一支麦克风录多人时尤其如此）：结合内容判断是谁说的；判断不了就不写人名，不要张冠李戴。
4. 引用原话时附时间戳，格式 (mm:ss)，超过一小时写 (h:mm:ss)。逐字稿里的 00:12:30.610 换算成 (12:30)。
5. 用简洁的书面中文，一句话说清一件事；同一条信息不要在几个部分里重复。
6. 输出纯 Markdown，不要用代码块包起来，不要开场白和结束语。
7. 第一行必须是 `TOPIC: <不超过15字的主题>`，第二行起是正文。主题写实际讨论的内容，不写“会议纪要”“访谈”这类类型词。"""


# ---------- 通用 ----------
def out(obj):
    print(json.dumps(obj, ensure_ascii=False), flush=True)


def load_json(p, default):
    try:
        return json.loads(Path(p).read_text())
    except Exception:
        return default


def save_json(p, obj):
    Path(p).parent.mkdir(parents=True, exist_ok=True)
    tmp = Path(f"{p}.{os.getpid()}.tmp")  # 每个进程用自己的临时文件，避免并发写互相覆盖
    tmp.write_text(json.dumps(obj, ensure_ascii=False, indent=1))
    tmp.replace(p)


@contextlib.contextmanager
def state_lock():
    """state.json 的读-改-写要串行：导入、从列表移除、撤销可能同时发生。"""
    HOME.mkdir(parents=True, exist_ok=True)
    with open(HOME / ".state.lock", "w") as fd:
        fcntl.flock(fd, fcntl.LOCK_EX)
        try:
            yield
        finally:
            fcntl.flock(fd, fcntl.LOCK_UN)


def update_state(fn):
    with state_lock():
        state = load_json(STATE, {"imported": {}})
        state.setdefault("imported", {})
        result = fn(state)
        save_json(STATE, state)
        return result


def wav_info(path):
    """读 RIFF 块（BWF 有 bext/iXML/PAD 等额外块），返回 data 位置和格式。"""
    try:
        fsize = os.path.getsize(path)
        with open(path, "rb") as f:
            if f.read(4) != b"RIFF":
                return None
            f.read(4)
            if f.read(4) != b"WAVE":
                return None
            fmt = None
            while True:
                h = f.read(8)
                if len(h) < 8:
                    return None
                cid, size = h[:4], struct.unpack("<I", h[4:])[0]
                if cid == b"fmt ":
                    fmt = f.read(size)
                    if size & 1:
                        f.read(1)
                elif cid == b"data":
                    if not fmt:
                        return None
                    ch, _rate, brate, align, bits = struct.unpack("<HIIHH", fmt[2:16])
                    off = f.tell()
                    # 录音中途断电时头里的长度可能没写对，以文件实际大小为准
                    if size == 0 or off + size > fsize:
                        size = fsize - off
                    return {"offset": off, "size": size, "byte_rate": brate,
                            "align": align, "bits": bits}
                else:
                    f.seek(size + (size & 1), 1)
    except OSError:
        return None


def wav_duration(path):
    info = wav_info(path)
    return info["size"] / info["byte_rate"] if info and info["byte_rate"] else 0.0


def wav_peaks(path, n):
    """稀疏采样 n 个窗口的峰值（0~1），只读很少的数据，大文件也很快。"""
    info = wav_info(path)
    if not info or info["bits"] < 16 or n <= 0:
        return [0.0] * max(n, 0)
    align, width = info["align"], info["bits"] // 8
    frames = info["size"] // align
    win = 300
    full = float(1 << (info["bits"] - 1))
    peaks = []
    with open(path, "rb") as f:
        for i in range(n):
            start = max(0, min(frames - win, int((i + 0.5) / n * frames) - win // 2))
            f.seek(info["offset"] + start * align)
            buf = f.read(win * align)
            m = 0
            for k in range(0, len(buf) - width + 1, align):
                v = abs(int.from_bytes(buf[k:k + width], "little", signed=True))
                if v > m:
                    m = v
            peaks.append(m / full)
    return peaks


def group_peaks(segs, cache, n=24):
    total = sum(s["duration"] for s in segs) or 1.0
    vals = []
    for s in segs:
        k = max(1, round(n * s["duration"] / total))
        key = "%s:%d:%d" % (s["path"], os.path.getsize(s["path"]), k)
        if key not in cache:
            cache[key] = wav_peaks(s["path"], k)
            cache["_dirty"] = True
        vals += cache[key]
    if len(vals) > n:  # 取整后可能多出几格，均匀抽取
        vals = [vals[int(i * len(vals) / n)] for i in range(n)]
    top = max(vals) if vals else 0
    if top < 1e-4:
        return [0.0] * len(vals)
    return [round((v / top) ** 0.5, 2) for v in vals]


def seg_start(name):
    m = SEG_RE.match(name)
    return dt.datetime.strptime(m.group(3) + m.group(4), "%Y%m%d%H%M%S") if m else None


VARIANT_RANK = {"orig": 0, "": 1, "edit": 2}  # 同一段录音有多个版本时，优先用原始文件


def seg_identity(name):
    """一段录音的身份和版本：((TX, MIC, 时间, 另存标记), "orig"/"edit"/"")。

    设备可以把同一段录音存成原始（_orig）和处理后（_edit）两份，它们是同一段；
    导入时遇到同名不同内容会另存为 …_<数字>.wav，那是不同的录音，另存标记把它们区分开。"""
    m = SEG_RE.match(name)
    if not m:
        return None, ""
    parts = (m.group(5) or "").lower().split("_") if m.group(5) else []
    variant = parts[0] if parts and parts[0] in ("orig", "edit") else ""
    extra = "_".join(parts[1:] if variant else parts)
    return (m.group(1), m.group(2), m.group(3) + m.group(4), extra), variant


def fmt_dur(sec):
    sec = int(round(sec))
    h, m, s = sec // 3600, sec % 3600 // 60, sec % 60
    if h:
        return f"{h} 小时 {m} 分" if m else f"{h} 小时"
    if m:
        return f"{m} 分钟" if s < 30 or m >= 10 else f"{m} 分 {s} 秒"
    return f"{s} 秒"


class Cancelled(Exception):
    """用户在面板里点了取消（App 发来 SIGTERM）。"""


TOOL_HINTS = {
    "ffmpeg": "没有找到 ffmpeg，请先在终端运行 brew install ffmpeg",
    "lark-cli": "没有找到飞书命令行工具 lark-cli，请先安装并登录",
    "codex": "没有找到 Codex 命令行，请先安装并登录，或在面板里把“整理”换成别的方式",
    "cursor-agent": "没有找到 Cursor 命令行 cursor-agent，请先安装并登录，或在面板里把“整理”换成别的方式",
    "whisper-cli": "没有找到 whisper-cli，请先在终端运行 brew install whisper-cpp，或改用飞书妙记转写",
}
TOOL_NAMES = {"ffmpeg": "音频合并", "lark-cli": "飞书", "codex": "Codex", "cursor-agent": "Cursor",
              "whisper-cli": "本地转写"}
CURRENT_CHILD = None  # 正在跑的子进程；取消时连同它的子进程一起停掉


def kill_child():
    p = CURRENT_CHILD
    if p and p.poll() is None:
        with contextlib.suppress(ProcessLookupError, PermissionError):
            os.killpg(p.pid, signal.SIGTERM)


def run_cmd(args, cwd=None, timeout=None, input=None):
    """跑一个外部命令。子进程放在独立的进程组里，取消或超时时整组停掉，不会留下孤儿进程。"""
    global CURRENT_CHILD
    try:
        p = subprocess.Popen(args, cwd=cwd, text=True, start_new_session=True,
                             stdin=subprocess.PIPE if input is not None else subprocess.DEVNULL,
                             stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    except FileNotFoundError:
        raise RuntimeError(TOOL_HINTS.get(args[0], f"没有找到 {args[0]}"))
    CURRENT_CHILD = p
    try:
        so, se = p.communicate(input=input, timeout=timeout)
    except subprocess.TimeoutExpired:
        kill_child()
        p.communicate()
        name = TOOL_NAMES.get(args[0], args[0])
        raise RuntimeError(f"{name}超过 {max(1, int(timeout // 60))} 分钟没有响应，已停止。请检查网络后重试。")
    finally:
        CURRENT_CHILD = None
    return p.returncode, so, se


def lark_error_text(raw):
    """把 lark-cli 的报错翻译成能照着做的话。"""
    low = raw.lower()
    if any(k in low for k in ("access token", "access_token", "token expired", "invalid token", "unauthorized",
                              "not logged", "auth login", "99991661", "99991663", "99991668", "99991677")):
        return "飞书登录已过期，请在终端运行 lark-cli auth login 重新登录后重试。"
    if any(k in low for k in ("timeout", "timed out", "connection refused", "connection reset",
                              "network is unreachable", "no such host", "dial tcp")):
        return "连不上飞书，请检查网络后重试。"
    return "飞书调用失败：" + raw[:300]


def lark(*args, cwd=None, timeout=120):
    code, so, se = run_cmd(["lark-cli", *args, "--as", "user"], cwd=cwd, timeout=timeout)
    try:
        data = json.loads(so)
    except Exception:
        raise RuntimeError(lark_error_text((so or se).strip()))
    if not data.get("ok") and not data.get("data"):
        err = data.get("error") or data
        raise RuntimeError(lark_error_text(json.dumps(err, ensure_ascii=False)))
    return data


# ---------- 设备导入 ----------
ROOT_SESSION = "TX_ROOT"  # 录音直接放在设备根目录时用的文件夹名


def device_segments(volume):
    """返回 ([(session, name, path)], 认不出的 wav 数)；同一 MIC 序号有多个版本时优先 _orig。

    标准布局是 TX_MIC001_日期_时间/TX01_MIC001_….wav。蓝牙直连手机时编号是 TX00，
    文件夹命名官方没写，所以任何一层文件夹里、文件名符合规则的录音都收。"""
    picked, unknown = {}, 0
    vol = Path(volume)
    places = [(ROOT_SESSION, vol)] + [(d.name, d) for d in sorted(vol.iterdir())
                                     if d.is_dir() and not d.name.startswith(".")]
    for session, d in places:
        for f in sorted(d.iterdir()):
            if f.name.startswith(".") or f.suffix.lower() != ".wav":
                continue
            m = SEG_RE.match(f.name)
            if not m:
                unknown += 1
                continue
            key = (session, m.group(1), m.group(2), m.group(3) + m.group(4))
            if key not in picked or (m.group(5) or "").lower() == "orig":
                picked[key] = (session, f.name, f)
    return list(picked.values()), unknown


def same_content(a_path, b_path, chunk=65536):
    """大小相同时再比对开头和结尾，确认真是同一段录音（设备时钟不准时文件名可能重复）。"""
    if a_path.stat().st_size != b_path.stat().st_size:
        return False
    with open(a_path, "rb") as fa, open(b_path, "rb") as fb:
        if fa.read(chunk) != fb.read(chunk):
            return False
        size = a_path.stat().st_size
        fa.seek(max(0, size - chunk))
        fb.seek(max(0, size - chunk))
        return fa.read(chunk) == fb.read(chunk)


def cmd_import(a):
    imported = skipped = cleaned = 0
    errors = []
    now = time.time()
    try:
        segments, unknown = device_segments(a.volume)
    except OSError as e:
        out({"error": f"读不到设备里的文件：{e.strerror or e}。请重新插上设备。",
             "imported": 0, "skipped": 0, "cleaned": 0, "total": 0})
        return 1
    state = load_json(STATE, {})
    hidden = hidden_keys(state)
    known = state.get("imported") or {}
    local_orig = {}  # 每个设备文件夹在本机已有原始版本（_orig）的录音身份

    def has_local_orig(session, ident):
        if session not in local_orig:
            d = REC / session
            local_orig[session] = {seg_identity(f.name)[0] for f in d.glob("*.wav")
                                   if seg_identity(f.name)[1] == "orig"} if d.is_dir() else set()
        return ident in local_orig[session]

    for session, name, src in segments:
        key = f"{session}/{name}"
        if key in hidden:  # 用户从列表移除过的录音，不再导入
            skipped += 1
            continue
        ident, variant = seg_identity(name)
        if variant != "orig" and has_local_orig(session, ident):
            # 本机已经有这段的原始文件（设备上的原始文件可能已被清理，只剩处理后的版本）：
            # 同一段录音，不再导入第二份，也不删设备上这份（内容和本机那份不同，没法比对）
            skipped += 1
            continue
        try:
            size = src.stat().st_size
            rec = known.get(key) or {}
            stored = REC / session / (rec.get("stored") or name)
            if stored.exists() and same_content(src, stored):
                skipped += 1
                rec = update_state(lambda s: s["imported"].setdefault(
                    key, {"size": size, "at": now, "stored": stored.name}))
                # 只有确认本机那份和设备上的内容一致，才会清理设备上的文件
                if a.cleanup_days and now - rec["at"] >= a.cleanup_days * 86400:
                    src.unlink()
                    cleaned += 1
                continue
            dst = REC / session / name
            if dst.exists() or stored.exists():
                # 同名但内容不同：设备时钟重复了。另存一份，不覆盖原来的录音
                dst = dst.with_name(f"{dst.stem}_{int(now)}{dst.suffix}")
            dst.parent.mkdir(parents=True, exist_ok=True)
            tmp = dst.with_suffix(".part")
            shutil.copyfile(src, tmp)
            tmp.replace(dst)
            update_state(lambda s: s["imported"].__setitem__(
                key, {"size": size, "at": now, "stored": dst.name}))
            imported += 1
        except OSError as e:
            errors.append(f"{name}：{e.strerror or e}")
            if not Path(a.volume).exists():  # 设备被拔掉了，剩下的不用再试
                errors.append("设备在导入途中被拔出")
                break
    if cleaned:
        for sdir in Path(a.volume).iterdir():
            if sdir.is_dir() and SESSION_RE.match(sdir.name) and not any(
                    p for p in sdir.iterdir() if not p.name.startswith(".")):
                shutil.rmtree(sdir, ignore_errors=True)
        # 删文件改的是设备上的 FAT32：先把改动写进设备，面板才会说“可以拔出”，
        # 否则马上拔掉可能弄坏设备上剩下的录音
        os.sync()
    out({"imported": imported, "skipped": skipped, "cleaned": cleaned,
         "total": imported + skipped, "unknown": unknown, "errors": errors[:5]})


# ---------- 分组与列表 ----------
def fingerprint(segs):
    """一场录音由哪些片段组成（文件名 + 大小）。后来又导入了新片段，指纹就会变。"""
    raw = "|".join(f"{Path(s['path']).name}:{os.path.getsize(s['path'])}" for s in segs)
    return hashlib.sha1(raw.encode()).hexdigest()[:12]


def job_is_locked(gid):
    """有没有进程正在处理这场录音（处理时会对 jobs/<id>/.lock 加锁）。"""
    lock = JOBS / gid / ".lock"
    if not lock.exists():
        return False
    with open(lock, "a") as fd:
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            return True
        fcntl.flock(fd, fcntl.LOCK_UN)
        return False


def job_view(gid, fp):
    """给面板看的处理状态。磁盘上的 job.json 不改，只在这里换算：
    - running 但没有进程在处理：上次被强行中断了（App 被退出、Mac 重启）→ interrupted
    - 之前处理时的片段和现在不一样（后来又导入了新片段）→ changed"""
    job = load_json(JOBS / gid / "job.json", None)
    if not job:
        return None
    if job.get("status") == "running" and not job_is_locked(gid):
        job["status"] = "interrupted"
    if job.get("fingerprint") and job["fingerprint"] != fp and job.get("status") != "running":
        job["status"] = "changed"
    return job


def hidden_keys(state=None):
    state = state if state is not None else load_json(STATE, {})
    return {k for keys in (state.get("hidden") or {}).values() for k in keys}


def library_groups():
    groups = []
    if not REC.exists():
        return groups
    hidden = hidden_keys()
    for sdir in sorted(REC.iterdir()):
        if not sdir.is_dir():
            continue
        best = {}  # 录音身份 → (版本优先级, 文件)：同一段既有 _orig 又有 _edit 时只用一份
        for f in sorted(sdir.glob("*.wav")):
            if f"{sdir.name}/{f.name}" in hidden:
                continue
            ident, variant = seg_identity(f.name)
            if ident is None:
                continue
            rank = VARIANT_RANK[variant]
            if ident not in best or rank < best[ident][0]:
                best[ident] = (rank, f)
        segs = []
        for _, f in best.values():
            st = seg_start(f.name)
            if st:
                segs.append({"name": f.name, "path": str(f), "start": st,
                             "duration": wav_duration(f)})
        segs.sort(key=lambda s: s["start"])
        cur = []
        for s in segs:
            if cur:
                prev = cur[-1]
                gap = (s["start"] - prev["start"]).total_seconds() - prev["duration"]
                if gap > GAP_SECONDS:
                    groups.append(cur)
                    cur = []
            cur.append(s)
        if cur:
            groups.append(cur)
    result = []
    cache_path = HOME / "cache" / "peaks.json"
    cache = load_json(cache_path, {})
    for g in groups:
        gid = g[0]["start"].strftime("%Y%m%d_%H%M%S")
        total = sum(s["duration"] for s in g)
        fp = fingerprint(g)
        result.append({
            "id": gid,
            "start": g[0]["start"].isoformat(),
            "duration": round(total, 2),
            "duration_text": fmt_dur(total),
            "fingerprint": fp,
            "peaks": group_peaks(g, cache),
            "segments": [{"name": s["name"], "path": s["path"],
                          "start": s["start"].isoformat(),
                          "duration": round(s["duration"], 2)} for s in g],
            "job": job_view(gid, fp),
        })
    if cache.pop("_dirty", False):
        save_json(cache_path, cache)
    result.sort(key=lambda g: g["start"], reverse=True)
    return result


BUILTIN_ORDER = ["meeting", "interview", "verbatim", "requirements"]
TEMPLATE_KEYS = ["id", "name", "desc", "icon", "doc_title"]


def parse_template(path):
    parts = path.read_text().split("---", 2)
    if len(parts) < 3:
        return None
    meta = dict(re.findall(r"^(\w+):\s*\"?(.*?)\"?\s*$", parts[1], re.M))
    meta["prompt"] = parts[2].strip()
    meta.setdefault("id", path.stem)
    return meta


def load_templates():
    """内置模板在 core/templates；用户改过或新建的在 ~/Debrief/templates，同 id 覆盖内置。"""
    builtin = {}
    for f in sorted((HERE / "templates").glob("*.md")):
        t = parse_template(f)
        if t:
            builtin[t["id"]] = t
    tpls = {k: dict(v, builtin=True, modified=False, custom=False) for k, v in builtin.items()}
    if USER_TPL.exists():
        for f in sorted(USER_TPL.glob("*.md")):
            t = parse_template(f)
            if not t:
                continue
            is_builtin = t["id"] in builtin
            tpls[t["id"]] = dict(t, builtin=is_builtin, modified=is_builtin, custom=not is_builtin)
    return dict(sorted(tpls.items(), key=lambda kv: (
        BUILTIN_ORDER.index(kv[0]) if kv[0] in BUILTIN_ORDER else 99, kv[1].get("name", ""))))


def template_json(t):
    return {"id": t["id"], "name": t.get("name", t["id"]), "desc": t.get("desc", ""),
            "icon": t.get("icon", "doc.text"),
            "doc_title": t.get("doc_title", "{date} {topic}"), "prompt": t.get("prompt", ""),
            "builtin": t["builtin"], "modified": t["modified"], "custom": t["custom"]}


MERGED_AUDIO = ("merged.m4a", "merged16k.wav", "merged.part.m4a", "merged16k.part.wav")


def drop_merged_audio(job_dir):
    """处理完成（或判定没有说话内容）后，合并出来的中间音频就用不上了：逐字稿已经缓存，
    原始录音也还在，真要重新转写时会再合并。删掉它们，长会议能省下每小时一两百 MB。"""
    for name in MERGED_AUDIO:
        with contextlib.suppress(OSError):
            (Path(job_dir) / name).unlink()


def cmd_list(a):
    groups = library_groups()
    # 顺手清掉旧版本留下的中间音频（之前处理完不会删）
    for g in groups:
        if (g.get("job") or {}).get("status") in ("done", "silent"):
            drop_merged_audio(JOBS / g["id"])
    out({"home": str(HOME), "groups": groups,
         "templates": [template_json(t) for t in load_templates().values()]})


def cmd_template(a):
    """模板管理。save 从标准输入读 JSON：{id?, name, desc, doc_title, prompt}。"""
    USER_TPL.mkdir(parents=True, exist_ok=True)
    if a.action == "save":
        data = json.loads(sys.stdin.read() or "{}")
        tid = re.sub(r"[^A-Za-z0-9_-]", "", data.get("id") or "") or \
            "custom_" + dt.datetime.now().strftime("%Y%m%d%H%M%S")
        clean = lambda s: str(s or "").replace("\n", " ").replace('"', "”").strip()
        text = "---\n" + "".join(f'{k}: "{clean(v)}"\n' if k == "doc_title" else f"{k}: {clean(v)}\n"
                                 for k, v in [("id", tid), ("name", data.get("name") or "未命名模板"),
                                              ("desc", data.get("desc")), ("icon", data.get("icon") or "doc.text"),
                                              ("doc_title", data.get("doc_title") or "{date} {topic}")])
        text += "---\n" + (data.get("prompt") or "").strip() + "\n"
        try:
            tmp = USER_TPL / f".{tid}.md.tmp"
            tmp.write_text(text)
            tmp.replace(USER_TPL / f"{tid}.md")
        except OSError as e:
            out({"error": f"模板没保存成功：{e.strerror or e}"})
            return 1
        out({"ok": True, "id": tid})
    elif a.action in ("reset", "delete"):
        p = USER_TPL / f"{a.id}.md"
        if p.exists():
            p.unlink()
        out({"ok": True, "id": a.id})
    elif a.action == "duplicate":
        src = load_templates().get(a.id)
        if not src:
            out({"error": f"找不到模板 {a.id}"})
            return 1
        tid = "custom_" + dt.datetime.now().strftime("%Y%m%d%H%M%S")
        sys.stdin = __import__("io").StringIO(json.dumps(dict(
            template_json(src), id=tid, name=src.get("name", "") + " 副本")))
        a.action = "save"
        return cmd_template(a)
    return 0


def cmd_account(a):
    """设置 · 服务：飞书 CLI 当前登录的账号（名字和头像），只读。"""
    code, so, se = run_cmd(["lark-cli", "api", "GET", "/open-apis/authen/v1/user_info", "--as", "user"],
                           timeout=20)
    try:
        data = json.loads(so)
        u = data.get("data") or {}
        if u.get("name"):
            out({"ok": True, "name": u["name"],
                 "avatar": u.get("avatar_middle") or u.get("avatar_url") or u.get("avatar_thumb") or ""})
            return 0
        err = data.get("error") or data.get("msg") or ""
    except Exception:
        err = (so or se).strip()[:200]
    if not shutil.which("lark-cli"):
        err = "没有找到飞书 CLI（lark-cli）"
    out({"ok": False, "error": str(err) or "未登录"})
    return 0


def cmd_locate(a):
    """一场录音的文件在哪：本机录音库里的片段，以及（插着的）设备上对应的原始文件。

    本机文件名可能和设备上不同（同名不同内容时另存过），所以按导入记录反查；
    录音放在设备根目录时，设备上没有那层文件夹；本机用的是原始版本、设备上只剩处理后
    版本（或反过来）时，也算找到。"""
    g = {x["id"]: x for x in library_groups()}.get(a.group)
    if not g:
        out({"error": f"找不到录音 {a.group}"})
        return 1
    local = [s["path"] for s in g["segments"] if Path(s["path"]).exists()]
    reverse = {}
    for key, rec in (load_json(STATE, {}).get("imported") or {}).items():
        session, _, name = key.partition("/")
        reverse[f"{session}/{(rec or {}).get('stored') or name}"] = (session, name)
    device = []
    for p in (s["path"] for s in g["segments"]):
        rel = Path(p).relative_to(REC)
        session, name = reverse.get(rel.as_posix(), (rel.parts[0], rel.name))
        swapped = re.sub(r"_(orig|edit)(?=\.wav$)",
                         lambda m: "_edit" if m.group(1) == "orig" else "_orig", name, flags=re.I)
        hit = None
        for vol in a.volume or []:
            base = Path(vol) if session == ROOT_SESSION else Path(vol) / session
            hit = next((str(c) for c in (base / name, base / swapped) if c.exists()), None)
            if hit:
                break
        if hit and hit not in device:
            device.append(hit)
    out({"local": local, "device": device, "segments": len(g["segments"])})
    return 0


def cmd_hide(a):
    """从列表移除一场录音：整组隐藏，以后插上设备也不再导入。
    本地文件和设备上的原文件都不删，`unhide` 可以恢复。"""
    groups = {g["id"]: g for g in library_groups()}
    g = groups.get(a.group)
    if not g:
        out({"error": f"找不到录音 {a.group}"})
        return 1
    keys = [str(Path(s["path"]).relative_to(REC)) for s in g["segments"]]
    update_state(lambda s: s.setdefault("hidden", {}).__setitem__(a.group, keys))
    out({"ok": True, "group": a.group, "segments": len(keys)})
    return 0


def cmd_unhide(a):
    removed = update_state(lambda s: (s.get("hidden") or {}).pop(a.group, None))
    out({"ok": removed is not None, "group": a.group})
    return 0


def cmd_mark_opened(a):
    job = Job(a.group)
    job.update(opened=True)
    out({"ok": True})


def cmd_stats(a):
    """设置 · 使用情况：只用本机录音库和生成记录统计。"""
    groups = library_groups()
    today = dt.date.today()
    since = today - dt.timedelta(days=a.days - 1)
    in_range = [g for g in groups if dt.datetime.fromisoformat(g["start"]).date() >= since]
    by_day = {}
    for g in in_range:
        d = dt.datetime.fromisoformat(g["start"]).date().isoformat()
        by_day.setdefault(d, {"minutes": 0.0, "count": 0})
        by_day[d]["minutes"] += g["duration"] / 60
        by_day[d]["count"] += 1
    days_sorted = sorted(by_day)
    # 连续天数
    longest = cur = 0
    prev = None
    for d in days_sorted:
        day = dt.date.fromisoformat(d)
        cur = cur + 1 if prev and (day - prev).days == 1 else 1
        longest = max(longest, cur)
        prev = day
    current = 0
    probe = today
    if probe.isoformat() not in by_day:
        probe -= dt.timedelta(days=1)
    while probe.isoformat() in by_day:
        current += 1
        probe -= dt.timedelta(days=1)
    # 文档与场景
    docs_total = codex_runs = req_count = 0
    scene = {}
    tpl_names = {k: v.get("name", k) for k, v in load_templates().items()}
    for g in in_range:
        job = g.get("job") or {}
        for tid, d in (job.get("docs") or {}).items():
            docs_total += 1
            scene[tid] = scene.get(tid, 0) + 1
            if job.get("engine") == "codex":
                codex_runs += 1
            if tid == "requirements":
                md = JOBS / g["id"] / "requirements.md"
                if md.exists():
                    req_count += len(re.findall(r"^###\s*R\d+", md.read_text(), re.M))
    weekday = [0] * 7
    for g in in_range:
        weekday[dt.datetime.fromisoformat(g["start"]).weekday()] += 1
    longest_g = max(in_range, key=lambda g: g["duration"], default=None)
    busiest = max(by_day.items(), key=lambda kv: kv[1]["count"], default=None)
    month = [g for g in groups if g["start"][:7] == today.isoformat()[:7]]
    total_sec = sum(g["duration"] for g in in_range)
    out({
        "since": since.isoformat(), "days": a.days,
        "first_use": min((g["start"][:10] for g in groups), default=None),
        "meetings": len(in_range), "hours": round(total_sec / 3600, 1),
        "active_days": len(by_day),
        "avg_minutes": round(total_sec / 60 / len(in_range)) if in_range else 0,
        "month_meetings": len(month), "docs": docs_total,
        "streak_longest": longest, "streak_current": current,
        "per_day": {d: round(v["minutes"], 1) for d, v in by_day.items()},
        "scenes": [{"id": k, "name": tpl_names.get(k, "逐字稿" if k == "transcript" else k), "count": v}
                   for k, v in sorted(scene.items(), key=lambda kv: -kv[1])],
        "top_weekday": weekday.index(max(weekday)) if any(weekday) else None,
        "longest": {"duration_text": longest_g["duration_text"], "start": longest_g["start"]} if longest_g else None,
        "busiest": {"date": busiest[0], "count": busiest[1]["count"]} if busiest else None,
        "codex_runs": codex_runs, "requirements": req_count,
    })


# ---------- 流水线 ----------
class Job:
    def __init__(self, gid):
        self.dir = JOBS / gid
        self.dir.mkdir(parents=True, exist_ok=True)
        self.path = self.dir / "job.json"
        self.data = load_json(self.path, {"group": gid})

    def update(self, **kw):
        self.data.update(kw, updated=dt.datetime.now().isoformat(timespec="seconds"))
        save_json(self.path, self.data)


def stage(name, state, **kw):
    out({"stage": name, "state": state, **kw})


def merge_audio(group, job, kind):
    """合并成一个文件。先写到 .part，完整写完才改名，中途被取消不会留下半截文件。"""
    target = job.dir / ("merged.m4a" if kind == "m4a" else "merged16k.wav")
    if target.exists():
        return target
    part = job.dir / ("merged.part.m4a" if kind == "m4a" else "merged16k.part.wav")
    lst = job.dir / "concat.txt"
    lst.write_text("".join("file '%s'\n" % s["path"].replace("'", "'\\''")
                           for s in group["segments"]))
    codec = ["-c:a", "aac", "-b:a", "64k"] if kind == "m4a" else ["-ar", "16000", "-c:a", "pcm_s16le"]
    code, _, err = run_cmd(["ffmpeg", "-hide_banner", "-loglevel", "error", "-y", "-f", "concat",
                            "-safe", "0", "-i", str(lst), "-ac", "1", *codec, str(part)])
    if code:
        part.unlink(missing_ok=True)
        raise RuntimeError("音频合并失败：" + err.strip()[:300])
    part.replace(target)
    return target


def mean_volume(audio):
    """整段的平均音量（dB）。读不出来时返回 None。"""
    code, _, err = run_cmd(["ffmpeg", "-hide_banner", "-nostats", "-i", str(audio),
                            "-af", "volumedetect", "-f", "null", "-"], timeout=600)
    m = re.search(r"mean_volume:\s*(-?[\d.]+) dB", err or "")
    return float(m.group(1)) if m else None


SILENT_MESSAGE = "没有识别到说话内容，录音可能是静音或离麦克风太远，没有生成文档。"
SILENT_DB = -60.0  # 平均音量低于这个值，基本可以确定是静音，不必上传


class Silent(Exception):
    """录音里没有说话内容。"""


def reset_job_cache(job):
    """片段变了：之前合并的音频、逐字稿、妙记和草稿都作废。已生成的文档挪到 previous_docs 留底。"""
    for p in list(job.dir.iterdir()):
        if p.name in ("job.json", ".lock"):
            continue
        if p.is_dir():
            shutil.rmtree(p, ignore_errors=True)
        else:
            p.unlink(missing_ok=True)
    prev = (job.data.get("previous_docs") or []) + list((job.data.get("docs") or {}).values())
    for k in ("docs", "minute_url", "minute_token", "file_token", "title", "doc_url", "opened"):
        job.data.pop(k, None)
    job.data["previous_docs"] = prev


# whisper 在静音上常见的幻觉输出
HALLUCINATION_RE = re.compile(r"字幕|訂閱|订阅|謝謝觀看|谢谢观看|Amara|請不吝|点赞|點贊")


def has_speech(transcript):
    """逐字稿里有没有真正的说话内容（去掉妙记的表头、关键词和 whisper 的静音幻觉）。"""
    body = []
    for line in transcript.splitlines()[1:]:
        t = line.strip()
        if not t or t == "Keywords:" or t.startswith("（本地转写"):
            continue
        t = re.sub(r"^\[\d+:\d+\]\s*", "", t)
        if HALLUCINATION_RE.search(t):
            continue
        body.append(t)
    text = "".join(body)
    # 至少要有几个汉字或字母，单纯的关键词行不算
    return len(re.findall(r"[\u4e00-\u9fffA-Za-z]", text)) >= 6


def asr_feishu(group, job, a):
    """上传 → 生成妙记 → 等逐字稿。每一步的结果都记在 job.json 里，
    中途失败或取消后重试，会从断开的地方接着做，不会重复上传、重复生成妙记。"""
    if not job.data.get("minute_token"):
        ftoken = job.data.get("file_token")
        if ftoken:
            stage("upload", "skip", msg="复用已上传的音频")
        else:
            audio = merge_audio(group, job, "m4a")
            stage("upload", "start")
            name = f"Debrief_{group['id']}.m4a"
            up = ["drive", "+upload", "--file", audio.name, "--name", name]
            if a.folder_token:
                up += ["--folder-token", a.folder_token]
            ftoken = lark(*up, cwd=job.dir, timeout=1800)["data"]["file_token"]
            job.update(file_token=ftoken)
            stage("upload", "done")
        stage("transcribe", "start", msg="飞书妙记转写中")
        minute = lark("minutes", "+upload", "--file-token", ftoken)["data"]
        job.update(minute_url=minute["minute_url"], minute_token=minute["minute_token"])
    else:
        stage("upload", "skip", msg="复用已生成的妙记")
        stage("transcribe", "start", msg="等待妙记出逐字稿")
    token, url = job.data["minute_token"], job.data["minute_url"]
    deadline = time.time() + 3 * 3600
    empty_tries = net_errors = 0
    while True:
        code, so, se = run_cmd(["lark-cli", "minutes", "+detail", "--as", "user",
                                "--minute-tokens", token, "--transcript",
                                "--output-dir", "minute", "--overwrite"], cwd=job.dir, timeout=120)
        try:
            item = json.loads(so)["data"]["minutes"][0]
        except Exception:
            # 网络抖一下不算失败：连续 5 分钟都读不到才放弃，重试时还能接着等这条妙记
            net_errors += 1
            if net_errors >= 30:
                raise RuntimeError(lark_error_text((so or se).strip()))
            stage("transcribe", "progress", msg="网络不稳，正在重连飞书")
            time.sleep(10)
            continue
        net_errors = 0
        tf = (item.get("artifacts") or {}).get("transcript_file")
        if tf:
            text = (job.dir / tf).read_text()
            # 妙记刚就绪时逐字稿可能还是空的，多等一会儿再下结论
            if has_speech(text) or empty_tries >= 6:
                return text, url
            empty_tries += 1
            stage("transcribe", "progress", msg="等待妙记出逐字稿")
            time.sleep(10)
            continue
        if not item.get("retryable"):
            # 妙记本身出错（比如被删了）：清掉记录，下次重新上传生成
            job.data.pop("minute_token", None)
            job.data.pop("minute_url", None)
            job.update()
            raise RuntimeError("妙记生成失败：" + str(item.get("error")))
        if time.time() > deadline:
            raise RuntimeError("妙记 3 小时还没出结果，请稍后重试（会接着等这条妙记，不会重新上传）。")
        time.sleep(10)


def asr_local(group, job, a):
    audio = merge_audio(group, job, "wav16k")
    stage("transcribe", "start", msg="本地 whisper 转写中")
    if not a.whisper_model:
        raise RuntimeError("还没设置本地转写的模型文件：请在 设置 › 服务 › 本地 里填写 ggml 模型文件的路径。")
    model = os.path.expanduser(a.whisper_model)
    if not Path(model).exists():
        raise RuntimeError(f"找不到 whisper 模型：{model}（可在设置里修改）")
    code, _, err = run_cmd(["whisper-cli", "-m", model, "-l", a.whisper_lang or "auto", "-oj", "-sns",
                            "-of", str(job.dir / "whisper"), "-f", str(audio)], timeout=4 * 3600)
    if code:
        raise RuntimeError("whisper 转写失败：" + err.strip()[-300:])
    segs = load_json(job.dir / "whisper.json", {}).get("transcription", [])
    lines = []
    for s in segs:
        t = s["timestamps"]["from"].split(",")[0]
        hh, mm, ss = t.split(":")
        lines.append(f"[{int(hh) * 60 + int(mm):02d}:{ss}] {s['text'].strip()}")
    return "（本地转写，未区分说话人）\n\n" + "\n".join(lines), ""


# 整理只需要读写文字。逐字稿是会议里任何人说的话，不能让它借 Codex 去跑命令、读电脑里的文件、
# 调用用户装的插件（邮箱、浏览器、电脑操控等），所以这些能力全部关掉。
CODEX_TOOL_FEATURES = ["shell_tool", "unified_exec", "apps", "plugins", "browser_use",
                       "browser_use_external", "computer_use", "in_app_browser",
                       "web_search_request", "standalone_web_search"]
_codex_features = None


def codex_disable_flags():
    """只关这台 Codex 认识的功能（不认识的名字 Codex 会直接报错）。"""
    global _codex_features
    if _codex_features is None:
        try:
            code, so, _ = run_cmd(["codex", "features", "list"], timeout=20)
            _codex_features = {line.split()[0] for line in so.splitlines() if line.strip()} if code == 0 else set()
        except RuntimeError:
            _codex_features = set()
    flags = []
    for f in CODEX_TOOL_FEATURES:
        if f in _codex_features:
            flags += ["--disable", f]
    return flags


def run_codex(prompt, job, a):
    o = job.dir / ".codex_out.md"
    o.unlink(missing_ok=True)
    # 不读用户的 config.toml（里面的 MCP 服务器、插件、规则都不加载），在一个空目录里跑
    args = ["codex", "exec", "--skip-git-repo-check", "--sandbox", "read-only", "--ephemeral",
            "--ignore-user-config", "--ignore-rules", *codex_disable_flags(),
            "-c", f"model_reasoning_effort={a.codex_effort}"]
    if a.codex_model:  # 留空：用 Codex 自带的默认模型
        args += ["-m", a.codex_model]
    with tempfile.TemporaryDirectory(prefix="debrief-codex-") as empty:
        code, _, err = run_cmd(args + ["-o", str(o), "-"], cwd=empty, input=prompt, timeout=1800)
    if code or not o.exists():
        msg = "\n".join(l for l in err.splitlines() if "ERROR" in l) or err.strip()[-300:]
        if "model" in msg.lower() and ("not supported" in msg.lower() or "not_found" in msg.lower()
                                       or "not found" in msg.lower()):
            raise RuntimeError("Codex 不支持当前模型：请在 设置 › 服务 › Codex 里换一个你的账号能用的模型。"
                               + msg[:200])
        raise RuntimeError("Codex 处理失败：" + msg[:400])
    return o.read_text()


# Cursor 的只读问答模式（ask）默认还能读电脑上的任何文件。逐字稿里任何人说的话都不能借它去读文件、
# 跑命令、联网，所以在空目录里放一份权限设置，把这些全部拒掉（拒绝优先于用户自己的允许列表）。
CURSOR_DENY = {"permissions": {"allow": [], "deny": [
    "Read(**)", "Read(/**)", "Write(**)", "Write(/**)", "Shell(*)", "WebFetch(*)", "Mcp(*:*)"]}}


def cursor_error_text(raw):
    """把 cursor-agent 的报错翻译成能照着做的话。"""
    low = raw.lower()
    if "not included" in low or "actionrequired" in low or "buy credits" in low:
        return ("Cursor 不能用这个模型（不在套餐额度里，或者本周额度用完了）：请在 设置 › 服务 › Cursor 里换一个模型，"
                "留空用 Auto。" + raw.strip()[-200:])
    if any(k in low for k in ("not authenticated", "not logged", "unauthorized", "please log in", "agent login")):
        return "Cursor 没有登录或登录已过期，请在终端运行 cursor-agent login 后重试。"
    if any(k in low for k in ("cannot use this model", "model not found", "invalid model", "unknown model")):
        return "Cursor 不认识这个模型：请在 设置 › 服务 › Cursor 里改模型名（可运行 cursor-agent --list-models 查看），留空用 Auto。"
    return "Cursor 处理失败：" + raw.strip()[-400:]


def run_cursor(prompt, job, a):
    # 留空用 Auto（Cursor 自动选模型）；不跟着 cursor-agent 上次手动选的模型走，那个可能不在套餐额度里
    args = ["cursor-agent", "-p", "--mode", "ask", "--output-format", "text", "--trust",
            "--sandbox", "enabled", "--model", a.cursor_model or "auto"]
    with tempfile.TemporaryDirectory(prefix="debrief-cursor-") as empty:
        (Path(empty) / ".cursor").mkdir()
        (Path(empty) / ".cursor" / "cli.json").write_text(json.dumps(CURSOR_DENY))
        code, so, err = run_cmd(args + ["--workspace", empty], cwd=empty, input=prompt, timeout=1800)
    if code or not so.strip():
        raise RuntimeError(cursor_error_text(err.strip() or so.strip() or f"退出码 {code}"))
    return so


LOCAL_CTX_MIN, LOCAL_CTX_MAX = 8192, 16384  # 16GB 内存的 Mac 跑 8B 模型，16k 上下文比较稳妥
LOCAL_SINGLE_PASS = 12000  # 逐字稿不超过这么多字，一次整理；更长的先分段提炼
LOCAL_CHUNK = 8000
_ollama_root = {}


def ollama_root(url):
    """本地服务是不是 Ollama。是的话返回它的根地址（去掉 /v1），否则 None。
    Ollama 的 OpenAI 兼容接口不认 num_ctx，默认上下文只有 2k~4k，超出部分会被悄悄丢掉，
    所以要换成它自己的 /api/chat 接口才能把上下文开够。"""
    base = url.rstrip("/")
    if base not in _ollama_root:
        root = base[:-3] if base.endswith("/v1") else base
        try:
            with urllib.request.urlopen(root + "/api/version", timeout=3) as r:
                ok = "version" in json.load(r)
        except Exception:
            ok = False
        _ollama_root[base] = root if ok else None
    return _ollama_root[base]


def context_size(prompt):
    """按提示词长度估算要开多大的上下文（中文大约一个字一个 token，再给输出留 3000）。"""
    need = int(len(prompt) * 1.1) + 3000
    size = LOCAL_CTX_MIN
    while size < need and size < LOCAL_CTX_MAX:
        size *= 2
    return min(size, LOCAL_CTX_MAX)


def post_json(url, payload, timeout=1800):
    req = urllib.request.Request(url, data=json.dumps(payload).encode(),
                                 headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.load(r)


def run_local_llm(prompt, job, a):
    messages = [{"role": "user", "content": prompt}]
    root = ollama_root(a.local_url)
    try:
        if root:
            res = post_json(root + "/api/chat", {
                "model": a.local_model, "stream": False, "messages": messages,
                "options": {"num_ctx": context_size(prompt)}})
            text = (res.get("message") or {}).get("content", "")
            if res.get("done_reason") == "length":
                raise RuntimeError("本地模型的输出被截断了，可以换一个上下文更大的模型，或改用 Codex、Cursor 整理。")
        else:
            res = post_json(a.local_url.rstrip("/") + "/chat/completions",
                            {"model": a.local_model, "stream": False, "messages": messages})
            choice = res["choices"][0]
            text = choice["message"]["content"]
            if choice.get("finish_reason") == "length":
                raise RuntimeError("本地模型的输出被截断了，请在模型服务里把上下文长度调大，或改用 Codex、Cursor 整理。")
    except RuntimeError:
        raise
    except urllib.error.HTTPError as e:
        detail = e.read().decode("utf-8", "replace")[:200]
        raise RuntimeError(f"本地模型服务报错（{e.code}）：{detail}")
    except Exception as e:
        raise RuntimeError(f"本地模型服务不可用（{a.local_url}）：{e}")
    if not text.strip():
        raise RuntimeError("本地模型没有返回内容，请确认模型名称是否正确。")
    return re.sub(r"<think>.*?</think>", "", text, flags=re.S)


def ai_process(transcript, tpl, group, job, a, stage_id):
    llm = {"codex": run_codex, "cursor": run_cursor}.get(a.engine, run_local_llm)
    start = dt.datetime.fromisoformat(group["start"])
    head = [tpl["prompt"], COMMON_RULES,
            f"用户的补充说明（和上面要求冲突时，以这里为准）：{a.note}" if a.note else "",
            f"录音时间：{start:%Y-%m-%d %H:%M}　时长：{group['duration_text']}"]
    # 飞书逐字稿第一行是“生成逐字稿的时间|时长”，不是录音时间，留着会让 AI 以为时间对不上
    body = re.sub(r"\A\d{4}-\d{2}-\d{2} \d{1,2}:\d{2}(:\d{2})?[^\n]*\|[^\n]*\n+", "", transcript)
    # 本地小模型上下文有限：长逐字稿先分段提炼，再按模板汇总
    if a.engine == "local" and len(body) > LOCAL_SINGLE_PASS:
        chunks = [body[i:i + LOCAL_CHUNK] for i in range(0, len(body), LOCAL_CHUNK)]
        notes = []
        for i, c in enumerate(chunks, 1):
            stage(stage_id, "progress", msg=f"分段提炼 {i}/{len(chunks)}")
            notes.append(llm("提取以下逐字稿片段的要点，保留关键原话与时间戳，不要编造：\n" + c, job, a))
        body = "\n\n".join(notes)
    prompt = "\n\n".join(filter(None, head + ["逐字稿：\n<<<\n" + body + "\n>>>"]))
    return split_topic(llm(prompt, job, a))


TOPIC_RE = re.compile(r"^[\s>*_`#-]*topic\s*[:：]\s*(.+?)\s*$", re.I)


def split_topic(raw):
    """从 AI 输出里取出主题行。容忍全角冒号、加粗、标题符号、外面包了代码块等写法，
    只在开头几行里找；找不到就没有主题，正文原样保留。"""
    text = raw.strip()
    fence = re.match(r"^```[^\n]*\n(.*?)\n?```\s*$", text, re.S)
    if fence:
        text = fence.group(1).strip()
    lines = text.splitlines()
    for i, line in enumerate(lines[:3]):
        m = TOPIC_RE.match(line)
        if m:
            topic = m.group(1).strip(" ：:*_`「」\"'")
            rest = "\n".join(lines[:i] + lines[i + 1:]).strip()
            return topic[:40], rest
    return "", text


MD_IMAGE_RE = re.compile(r"!\[([^\]]*)\]\([^)]*\)")


def strip_images(body):
    """AI 整理出来的正文里不该有图片。飞书写入 Markdown 时会去下载图片地址，
    万一逐字稿里的话诱导模型写出一个图片链接，就成了把内容带出去的通道，所以发布前去掉，只留说明文字。"""
    return MD_IMAGE_RE.sub(lambda m: m.group(1), body)


def publish_doc(job, a, title, text, fname):
    (job.dir / fname).write_text(text)
    if a.no_publish:
        return "file://" + str(job.dir / fname)
    args = ["docs", "+create", "--doc-format", "markdown", "--title", title, "--content", "@" + fname]
    if a.folder_token:
        args += ["--parent-token", a.folder_token]
    return lark(*args, cwd=job.dir)["data"]["document"]["url"]


class _KeepUnknown(dict):
    """自定义文档标题里写了不认识的占位符（比如 {客户}）时原样保留，不报错。"""
    def __missing__(self, key):
        return "{" + key + "}"


def escape_md(text, raw=False):
    """飞书 Markdown 会把 ~ $ < 当成删除线、公式、标签。AI 写的正文只转义这几个；
    逐字稿是原话，连 * _ [ ] 和行首的 # - + > 也转义，原样显示。"""
    text = text.replace("\\", "\\\\") if raw else text
    text = re.sub(r"(?<!\\)([~$])", r"\\\1", text)
    text = re.sub(r"<(?!/?(?:b|u|i|br)\b)", r"\\<", text)
    if raw:
        text = re.sub(r"([*_\[\]])", r"\\\1", text)
        text = re.sub(r"(?m)^(\s*)([#+>-])", r"\1\\\2", text)
    return text


def cmd_run(a):
    groups = {g["id"]: g for g in library_groups()}
    group = groups.get(a.group)
    if not group:
        out({"error": f"找不到录音 {a.group}"})
        return 1
    tpls = load_templates()
    wanted = [t for t in a.template.split(",") if t in tpls] or [next(iter(tpls))]
    job = Job(group["id"])

    # 同一场录音同时只能有一个进程在处理（防止重复点击、开了两个 App）
    lock_fd = open(job.dir / ".lock", "w")
    try:
        fcntl.flock(lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        out({"error": "这场录音正在处理中，请等它完成。"})
        return 1

    # App 点“取消”或退出时会发 SIGTERM：停掉正在跑的子进程，把状态记成“已取消”
    def on_term(*_):
        kill_child()
        raise Cancelled()
    signal.signal(signal.SIGTERM, on_term)

    # 片段变了（后来又导入了新片段）：之前的缓存全部作废，从头处理
    if job.data.get("fingerprint") and job.data["fingerprint"] != group["fingerprint"]:
        reset_job_cache(job)
    job.update(status="running", asr=a.asr, engine=a.engine, templates=wanted, error=None,
               fingerprint=group["fingerprint"], failed_stage=None)
    docs = dict(job.data.get("docs") or {})
    made = []
    cur = "merge"
    try:
        stage("merge", "start", msg=f"{len(group['segments'])} 段 · {group['duration_text']}")
        tfile = job.dir / f"transcript_{a.asr}.txt"
        minute_url = job.data.get("minute_url", "") if a.asr == "feishu" else ""
        if tfile.exists():  # 之前转写过（包括判定为静音的）：直接复用，不再上传
            transcript = tfile.read_text()
            stage("merge", "done")
            stage("upload", "skip")
            stage("transcribe", "skip", msg="复用已有逐字稿")
        else:
            audio = merge_audio(group, job, "m4a" if a.asr == "feishu" else "wav16k")
            stage("merge", "done")
            cur = "transcribe"
            vol = mean_volume(audio)
            if vol is not None and vol < SILENT_DB:  # 明显是静音：不上传、不转写
                tfile.write_text("（静音，平均音量 %.0f dB）\n" % vol)
                raise Silent()
            if a.asr == "feishu":
                transcript, minute_url = asr_feishu(group, job, a)
            else:
                stage("upload", "skip")
                transcript, minute_url = asr_local(group, job, a)
            tfile.write_text(transcript)
            stage("transcribe", "done")
        if not has_speech(transcript):
            raise Silent()

        start = dt.datetime.fromisoformat(group["start"])
        engine_name = {"codex": "Codex", "cursor": "Cursor", "local": "本地模型", "none": "未整理"}[a.engine]

        def header(tpl_name):
            meta = [f"录音 {start:%Y-%m-%d %H:%M}", f"时长 {group['duration_text']}",
                    f"{len(group['segments'])} 段", "转写 " + ("飞书妙记" if a.asr == "feishu" else "本地")]
            if tpl_name:
                meta.append(f"模板 {tpl_name}")
            meta.append("整理 " + engine_name)
            return "> " + " · ".join(meta) + (f" · [妙记原文]({minute_url})" if minute_url else "")

        def record(tid, name, title, url):
            entry = {"template": tid, "name": name, "title": title, "doc_url": url}
            docs[tid] = entry
            made.append(entry)
            job.update(docs=docs, minute_url=minute_url or None)
            stage("doc:" + tid, "done", title=title, doc_url=url)

        def already(tid):
            """这个场景之前已经生成过文档：续做时跳过，除非是用户主动要求重新生成。"""
            d = docs.get(tid)
            if d and d.get("doc_url") and not a.force:
                stage("doc:" + tid, "skip", msg="已有文档", title=d.get("title"), doc_url=d["doc_url"])
                return True
            return False

        if a.engine == "none":
            cur = "doc:transcript"
            if not already("transcript"):
                stage(cur, "start", msg="写入飞书文档")
                title = f"{start:%Y-%m-%d} 逐字稿｜{start:%H:%M} 录音"
                url = publish_doc(job, a, title, header(None) + "\n\n## 逐字稿\n\n"
                                  + escape_md(transcript, raw=True) + "\n", "doc_transcript.md")
                record("transcript", "逐字稿", title, url)
        else:
            for tid in wanted:
                tpl = tpls[tid]
                name = tpl.get("name", tid)
                cur = "doc:" + tid
                if already(tid):
                    continue
                # 整理结果先存草稿：写飞书失败时重试只需重新写入，不用再让 Codex 跑一遍
                draft_path = job.dir / f"draft_{tid}.json"
                draft = load_json(draft_path, None)
                key = {"engine": a.engine, "note": a.note, "prompt": tpl.get("prompt", "")}
                if draft and draft.get("key") == key and not a.force:
                    topic, body = draft["topic"], draft["body"]
                    stage(cur, "progress", msg="复用已整理好的内容")
                else:
                    stage(cur, "start", msg=engine_name + " 整理中")
                    topic, body = ai_process(transcript, tpl, group, job, a, cur)
                    save_json(draft_path, {"key": key, "topic": topic, "body": body})
                (job.dir / f"{tid}.md").write_text(body)
                topic = topic or f"{start:%H:%M} 录音"
                title = tpl.get("doc_title", "{date} {topic}").format_map(
                    _KeepUnknown(date=f"{start:%Y-%m-%d}", topic=topic))
                stage(cur, "progress", msg="写入飞书文档")
                url = publish_doc(job, a, title, header(name) + "\n\n" + escape_md(strip_images(body)) + "\n",
                                  f"doc_{tid}.md")
                record(tid, name, title, url)

        all_docs = list(docs.values())
        first = all_docs[0] if all_docs else {}
        extra = {"opened": False} if made else {}  # 有新文档才亮蓝点；全是跳过的保持原样
        job.update(status="done", title=first.get("title"), doc_url=first.get("doc_url"),
                   minute_url=minute_url or None, docs=docs,
                   finished=dt.datetime.now().isoformat(timespec="seconds"), **extra)
        drop_merged_audio(job.dir)
        out({"done": True, "docs": made, "minute_url": minute_url})
        return 0
    except Silent:
        job.update(status="silent", error=SILENT_MESSAGE, failed_stage="transcribe")
        drop_merged_audio(job.dir)
        out({"error": SILENT_MESSAGE, "silent": True, "stage": "transcribe"})
        return 1
    except Cancelled:
        job.update(status="cancelled", error="已取消", failed_stage=cur)
        out({"error": "已取消", "cancelled": True, "stage": cur})
        return 1
    except Exception as e:
        job.update(status="failed", error=str(e), failed_stage=cur)
        out({"error": str(e), "stage": cur, "docs": made})
        return 1
    finally:
        signal.signal(signal.SIGTERM, signal.SIG_DFL)
        fcntl.flock(lock_fd, fcntl.LOCK_UN)
        lock_fd.close()


USAGE_CACHE_SECONDS = 300
USAGE_SERVICES = ("codex", "cursor")


def read_codex_quota(timeout=12):
    """向 Codex 自带的本地服务（codex app-server，JSON-RPC 走标准输入输出）查账号额度。
    只是查询，不消耗额度。这个接口在 Codex 里还标着“实验性”，读不到就返回 None。"""
    import select
    try:
        p = subprocess.Popen(["codex", "app-server"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                             stderr=subprocess.DEVNULL, text=True, bufsize=1, start_new_session=True)
    except FileNotFoundError:
        return None
    try:
        for msg in ({"jsonrpc": "2.0", "id": 1, "method": "initialize",
                     "params": {"clientInfo": {"name": "debrief", "version": "1"}}},
                    {"jsonrpc": "2.0", "method": "initialized", "params": {}},
                    {"jsonrpc": "2.0", "id": 2, "method": "account/rateLimits/read", "params": {}}):
            p.stdin.write(json.dumps(msg) + "\n")
        p.stdin.flush()
        deadline = time.time() + timeout
        while time.time() < deadline:
            ready, _, _ = select.select([p.stdout], [], [], 0.5)
            if not ready:
                continue
            line = p.stdout.readline()
            if not line:
                break
            try:
                m = json.loads(line)
            except ValueError:
                continue
            if m.get("id") == 2:
                return m.get("result")
        return None
    except (OSError, ValueError):
        return None
    finally:
        with contextlib.suppress(ProcessLookupError, PermissionError):
            os.killpg(p.pid, signal.SIGTERM)
        with contextlib.suppress(subprocess.TimeoutExpired):
            p.wait(timeout=3)
        for f in (p.stdin, p.stdout):
            with contextlib.suppress(OSError):
                f.close()


def codex_usage():
    """Codex 账号额度：本周（或当前周期）已用多少、什么时候重置、积分余额。"""
    if not shutil.which("codex"):
        return {"ok": False, "error": "没有找到 Codex 命令行"}
    res = read_codex_quota()
    limits = (res or {}).get("rateLimits") or {}
    primary = limits.get("primary") or {}
    if not primary:
        return {"ok": False, "error": "读不到 Codex 额度（可能是 Codex 版本不支持，或者没有登录）"}
    credits = limits.get("credits") or {}
    return {
        "ok": True,
        "used_percent": primary.get("usedPercent"),
        "window_minutes": primary.get("windowDurationMins"),
        "resets_at": primary.get("resetsAt"),
        "has_credits": bool(credits.get("hasCredits")),
        "unlimited": bool(credits.get("unlimited")),
        "credits_balance": credits.get("balance"),
        "plan": limits.get("planType"),
        "reached": limits.get("rateLimitReachedType"),
        "usage_allowed": (res or {}).get("ordinaryUsageAllowed", True),
    }


def cursor_token():
    """cursor-agent 登录后存在钥匙串里的令牌。只读，没有就返回 None。"""
    try:
        r = subprocess.run(["security", "find-generic-password", "-s", "cursor-access-token", "-w"],
                           capture_output=True, text=True, timeout=10)
    except (OSError, subprocess.TimeoutExpired):
        return None
    tok = r.stdout.strip()
    return tok if r.returncode == 0 and tok.count(".") == 2 else None


def cursor_rpc(method, token, timeout=15):
    """Cursor 自己的后台接口（Cursor 编辑器和 cursor-agent 用的那个），只读查询，不消耗用量。"""
    req = urllib.request.Request(
        f"https://api2.cursor.sh/aiserver.v1.DashboardService/{method}", data=b"{}", method="POST",
        headers={"Authorization": "Bearer " + token, "Content-Type": "application/json",
                 "Connect-Protocol-Version": "1"})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.loads(r.read().decode())


def parse_cursor_usage(usage, plan):
    """把 Cursor 的 GetCurrentPeriodUsage 和 GetPlanInfo 整理成和 Codex 一样的字段。"""
    pct = ((usage or {}).get("planUsage") or {}).get("totalPercentUsed")
    if pct is None:
        return None
    info = (plan or {}).get("planInfo") or {}

    def num(v):
        try:
            return float(v)
        except (TypeError, ValueError):
            return None

    window = {"INCLUDED_USAGE_PERIOD_DAILY": 1440, "INCLUDED_USAGE_PERIOD_WEEKLY": 10080,
              "INCLUDED_USAGE_PERIOD_MONTHLY": 43200}.get(info.get("includedUsagePeriod"))
    start, end = num(usage.get("billingCycleStart")), num(usage.get("billingCycleEnd"))
    if window is None and start and end:
        window = round((end - start) / 60000)
    resets = num(info.get("includedUsageResetsAt")) or end
    # 超出后按量付费：开了就有上限或余额（单位是美分）
    spend = usage.get("spendLimitUsage") or {}
    limit = next((v for v in (num(spend.get(k)) for k in ("individualLimit", "pooledLimit")) if v), None)
    left = next((v for v in (num(spend.get(k)) for k in ("individualRemaining", "pooledRemaining"))
                 if v is not None), None)
    pct = float(pct)
    return {
        "ok": True,
        "used_percent": round(pct, 2),
        "window_minutes": window,
        "resets_at": resets / 1000 if resets else None,
        "has_credits": bool(limit or left),
        "unlimited": False,
        "credits_balance": f"{left / 100:.2f}" if left is not None else None,
        "plan": info.get("planName"),
        "reached": "plan" if pct >= 100 else None,
        "usage_allowed": True,
    }


def cursor_usage():
    """Cursor 账号本周期的用量。用 cursor-agent 的登录，只发给 Cursor 自己的服务器。"""
    token = cursor_token()
    if not token:
        if not shutil.which("cursor-agent"):
            return {"ok": False, "error": "没有找到 Cursor 命令行 cursor-agent"}
        return {"ok": False, "error": "没有登录 Cursor，在终端运行 cursor-agent login"}
    try:
        usage = cursor_rpc("GetCurrentPeriodUsage", token)
        try:
            plan = cursor_rpc("GetPlanInfo", token)
        except (urllib.error.URLError, OSError, ValueError):
            plan = {}
    except urllib.error.HTTPError as e:
        if e.code in (401, 403):
            return {"ok": False, "error": "Cursor 登录已过期，在终端运行 cursor-agent login"}
        return {"ok": False, "error": f"Cursor 暂时查不到用量（{e.code}）"}
    except (urllib.error.URLError, OSError, ValueError):
        return {"ok": False, "error": "连不上 Cursor，稍后再试"}
    return parse_cursor_usage(usage, plan) or {"ok": False, "error": "读不到 Cursor 用量（接口可能改了）"}


def cmd_usage(a):
    """订阅用量（Codex、Cursor）。查询不消耗额度。成功的结果缓存 5 分钟，--fresh 跳过缓存。"""
    cache = HOME / "cache" / f"usage_{a.service}.json"
    if not a.fresh:
        cached = load_json(cache, None)
        if cached and time.time() - cached.get("checked_at", 0) < USAGE_CACHE_SECONDS:
            out(cached)
            return 0
    info = {"codex": codex_usage, "cursor": cursor_usage}[a.service]()
    info["service"] = a.service
    if info.get("ok"):
        info["checked_at"] = time.time()
        save_json(cache, info)
    out(info)
    return 0


def cmd_doctor(a):
    """检查这次处理要用到的工具和登录状态。required 的项不通过时，App 不会开始处理，并显示 fix。"""
    items = []

    def add(iid, name, ok, detail, fix="", required=True):
        items.append({"id": iid, "name": name, "ok": bool(ok), "detail": detail,
                      "fix": "" if ok else fix, "required": required})

    def quick(args, timeout=15):
        try:
            return run_cmd(args, timeout=timeout)
        except RuntimeError as e:
            return 1, "", str(e)

    add("ffmpeg", "ffmpeg（合并音频）", shutil.which("ffmpeg"),
        "已安装" if shutil.which("ffmpeg") else "没有找到", "在终端运行 brew install ffmpeg")

    # 飞书：写文档总要用到；妙记转写也靠它
    if not shutil.which("lark-cli"):
        add("lark", "飞书命令行工具", False, "没有找到 lark-cli", "先安装飞书命令行工具 lark-cli，再在终端运行 lark-cli auth login")
    else:
        code, so, se = quick(["lark-cli", "whoami"])
        try:
            info = json.loads(so)
        except Exception:
            info = {}
        ok = bool(info.get("available")) and info.get("tokenStatus") not in ("expired", "invalid", "missing")
        add("lark", "飞书登录", ok, "已登录" if ok else "未登录或登录已过期",
            "在终端运行 lark-cli auth login 重新登录")

    if a.engine == "codex":
        if not shutil.which("codex"):
            add("codex", "Codex 命令行", False, "没有找到 codex",
                "安装 Codex 命令行并登录，或把“整理”换成别的方式")
        else:
            code, so, se = quick(["codex", "login", "status"])
            ok = code == 0 and "logged in" in (so + se).lower()
            add("codex", "Codex 登录", ok, "已登录" if ok else "未登录", "在终端运行 codex login")

    if a.engine == "cursor":
        if not shutil.which("cursor-agent"):
            add("cursor", "Cursor 命令行", False, "没有找到 cursor-agent",
                "安装 Cursor 命令行（cursor-agent）并登录，或把“整理”换成别的方式")
        else:
            code, so, se = quick(["cursor-agent", "status", "--format", "json"])
            try:
                ok = bool(json.loads(so).get("isAuthenticated"))
            except Exception:
                ok = False
            add("cursor", "Cursor 登录", ok, "已登录" if ok else "未登录", "在终端运行 cursor-agent login")

    if a.asr == "local":
        model = Path(os.path.expanduser(a.whisper_model)) if a.whisper_model else None
        have_model = bool(model and model.is_file())
        have_cli = shutil.which("whisper-cli")
        detail = ("已就绪" if have_cli and have_model else "没有找到 whisper-cli" if not have_cli
                  else "还没设置模型文件" if model is None else f"找不到模型文件 {model}")
        add("whisper", "本地转写（whisper.cpp）", bool(have_cli and have_model), detail,
            "在终端运行 brew install whisper-cpp" if not have_cli else "在设置 › 服务里填写正确的转写模型文件路径")

    if a.engine == "local":
        try:
            urllib.request.urlopen(a.local_url.rstrip("/") + "/models", timeout=3)
            ok = True
        except Exception:
            ok = False
        add("local_llm", "本地模型服务", ok, "可以连接" if ok else f"连不上 {a.local_url}",
            "先启动本地模型服务（例如 Ollama），或在设置 › 服务里改地址")

    out({"ok": all(i["ok"] for i in items if i["required"]), "items": items})
    return 0


def migrate_legacy_home():
    """改名前数据在 ~/Mini2S。新目录还不存在时整体改名过来；两个都在时不动，避免覆盖。"""
    if os.environ.get("DEBRIEF_HOME") or os.environ.get("MINI2S_HOME"):
        return
    if LEGACY_HOME.is_dir() and not HOME.exists():
        LEGACY_HOME.rename(HOME)


def main():
    migrate_legacy_home()
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="cmd", required=True)
    p = sub.add_parser("import")
    p.add_argument("--volume", required=True)
    p.add_argument("--cleanup-days", type=int, default=0)
    sub.add_parser("list")
    p = sub.add_parser("run")
    p.add_argument("--group", required=True)
    p.add_argument("--asr", default="feishu", choices=["feishu", "local"])
    p.add_argument("--engine", default="codex", choices=["codex", "cursor", "local", "none"])
    p.add_argument("--template", default="meeting")
    p.add_argument("--note", default="")
    p.add_argument("--folder-token", default="")
    p.add_argument("--codex-model", default="", help="留空用 Codex 自带的默认模型")
    p.add_argument("--codex-effort", default="medium")
    p.add_argument("--cursor-model", default="", help="留空用 Auto")
    p.add_argument("--local-url", default="http://localhost:11434/v1")
    p.add_argument("--local-model", default="qwen3:8b")
    p.add_argument("--whisper-model", default="", help="whisper.cpp 的 ggml 模型文件路径")
    p.add_argument("--whisper-lang", default="zh", help="本地转写的语言，auto 为自动识别")
    p.add_argument("--no-publish", action="store_true", help="只生成 doc.md，不写飞书（调试用）")
    p.add_argument("--force", action="store_true", help="已经生成过的场景也重新整理、重新生成文档")
    p = sub.add_parser("template")
    p.add_argument("action", choices=["save", "reset", "delete", "duplicate"])
    p.add_argument("--id", default="")
    p = sub.add_parser("mark-opened")
    p.add_argument("--group", required=True)
    p = sub.add_parser("stats")
    p.add_argument("--days", type=int, default=182)
    sub.add_parser("account")
    p = sub.add_parser("hide")
    p.add_argument("--group", required=True)
    p = sub.add_parser("unhide")
    p.add_argument("--group", required=True)
    p = sub.add_parser("locate")
    p.add_argument("--group", required=True)
    p.add_argument("--volume", action="append", help="插着的设备，可以给多个")
    p = sub.add_parser("usage")
    p.add_argument("--service", required=True, choices=USAGE_SERVICES)
    p.add_argument("--fresh", action="store_true", help="不用缓存，重新查")
    p = sub.add_parser("doctor")
    p.add_argument("--asr", default="feishu", choices=["feishu", "local"])
    p.add_argument("--engine", default="codex", choices=["codex", "cursor", "local", "none"])
    p.add_argument("--local-url", default="http://localhost:11434/v1")
    p.add_argument("--whisper-model", default="", help="whisper.cpp 的 ggml 模型文件路径")
    a = ap.parse_args()
    try:
        return {"import": cmd_import, "list": cmd_list, "run": cmd_run, "template": cmd_template,
                "mark-opened": cmd_mark_opened, "stats": cmd_stats, "account": cmd_account,
                "hide": cmd_hide, "unhide": cmd_unhide, "doctor": cmd_doctor, "usage": cmd_usage,
                "locate": cmd_locate}[a.cmd](a) or 0
    except Exception as e:
        out({"error": str(e)})
        return 1


if __name__ == "__main__":
    sys.exit(main())
