#!/usr/bin/env python3
"""Debrief 录音流水线核心（菜单栏 App 和终端共用）。

  debrief.py import --volume /Volumes/NO\\ NAME [--cleanup-days 7]
  debrief.py list
  debrief.py run --group 20261201_145658 --asr feishu|local --engine codex|local|none
                --template meeting [--note ...] [--folder-token ...] ...

所有输出均为 JSON；run 逐行输出进度事件（JSON Lines）。
数据目录：$DEBRIEF_HOME（默认 ~/Debrief；旧版的 ~/Mini2S 会在首次运行时自动改名过来）
  recordings/<设备文件夹>/<片段>.wav   从设备导入的原始录音
  jobs/<group_id>/                       合并音频、逐字稿、整理结果、job.json
  templates/                             用户自定义模板（同名覆盖内置）
"""
import argparse, datetime as dt, json, os, re, shutil, struct, subprocess, sys, time
import urllib.request
from pathlib import Path

HERE = Path(__file__).resolve().parent
LEGACY_HOME = Path.home() / "Mini2S"  # 改名前的数据目录
HOME = Path(os.environ.get("DEBRIEF_HOME") or os.environ.get("MINI2S_HOME") or Path.home() / "Debrief")
REC, JOBS, USER_TPL = HOME / "recordings", HOME / "jobs", HOME / "templates"
STATE = HOME / "state.json"
GAP_SECONDS = 10 * 60  # 同一次开机内，间隔不超过 10 分钟的片段视为同一场录音
SESSION_RE = re.compile(r"^TX_MIC\d+_\d{8}_\d{6}$")
SEG_RE = re.compile(r"^TX(\d+)_MIC(\d+)_(\d{8})_(\d{6})(?:_(\w+))?\.wav$", re.I)

os.environ["PATH"] = ":".join([str(Path.home() / ".local/bin"), "/opt/homebrew/bin",
                               "/usr/local/bin", os.environ.get("PATH", "/usr/bin:/bin")])

COMMON_RULES = """规则：
1. 只依据逐字稿内容，不编造；听不清或不确定的人名、数字标注（存疑）。
2. 引用原话时保留时间戳，格式 (mm:ss)。
3. 输出纯 Markdown，不要代码块包裹，不要寒暄。
4. 第一行必须是 `TOPIC: <不超过15字的主题>`，第二行起是正文。"""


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
    tmp = Path(str(p) + ".tmp")
    tmp.write_text(json.dumps(obj, ensure_ascii=False, indent=1))
    tmp.replace(p)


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


def fmt_dur(sec):
    sec = int(round(sec))
    h, m, s = sec // 3600, sec % 3600 // 60, sec % 60
    if h:
        return f"{h} 小时 {m} 分" if m else f"{h} 小时"
    if m:
        return f"{m} 分钟" if s < 30 or m >= 10 else f"{m} 分 {s} 秒"
    return f"{s} 秒"


def run_cmd(args, cwd=None, timeout=None):
    r = subprocess.run(args, cwd=cwd, text=True, capture_output=True, timeout=timeout)
    return r.returncode, r.stdout, r.stderr


def lark(*args, cwd=None):
    code, so, se = run_cmd(["lark-cli", *args, "--as", "user"], cwd=cwd)
    try:
        data = json.loads(so)
    except Exception:
        raise RuntimeError(f"lark-cli 无法解析输出：{(so or se).strip()[:300]}")
    if not data.get("ok") and not data.get("data"):
        err = data.get("error") or data
        raise RuntimeError(f"飞书调用失败：{json.dumps(err, ensure_ascii=False)[:300]}")
    return data


# ---------- 设备导入 ----------
def device_segments(volume):
    """返回 [(session, name, path)]；同一 MIC 序号有多个版本时优先 _orig。"""
    picked = {}
    for sdir in sorted(Path(volume).iterdir()):
        if not (sdir.is_dir() and SESSION_RE.match(sdir.name)):
            continue
        for f in sorted(sdir.iterdir()):
            m = SEG_RE.match(f.name)
            if not m or f.name.startswith("._"):
                continue
            key = (sdir.name, m.group(1), m.group(2), m.group(3) + m.group(4))
            if key not in picked or (m.group(5) or "").lower() == "orig":
                picked[key] = (sdir.name, f.name, f)
    return list(picked.values())


def cmd_import(a):
    state = load_json(STATE, {"imported": {}})
    imported = skipped = cleaned = 0
    now = time.time()
    hidden = hidden_keys(state)
    for session, name, src in device_segments(a.volume):
        dst = REC / session / name
        if f"{session}/{name}" in hidden:  # 用户从列表移除过的录音，不再导入
            skipped += 1
            continue
        size = src.stat().st_size
        key = f"{session}/{name}"
        if dst.exists() and dst.stat().st_size == size:
            skipped += 1
            state["imported"].setdefault(key, {"size": size, "at": now})
            rec = state["imported"][key]
            if a.cleanup_days and now - rec["at"] >= a.cleanup_days * 86400:
                src.unlink()
                cleaned += 1
            continue
        dst.parent.mkdir(parents=True, exist_ok=True)
        tmp = dst.with_suffix(".part")
        shutil.copyfile(src, tmp)
        tmp.replace(dst)
        state["imported"][key] = {"size": size, "at": now}
        imported += 1
    if cleaned:
        for sdir in Path(a.volume).iterdir():
            if sdir.is_dir() and SESSION_RE.match(sdir.name) and not any(
                    p for p in sdir.iterdir() if not p.name.startswith(".")):
                shutil.rmtree(sdir, ignore_errors=True)
    save_json(STATE, state)
    out({"imported": imported, "skipped": skipped, "cleaned": cleaned,
         "total": imported + skipped})


# ---------- 分组与列表 ----------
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
        segs = []
        for f in sorted(sdir.glob("*.wav")):
            if f"{sdir.name}/{f.name}" in hidden:
                continue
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
        job = load_json(JOBS / gid / "job.json", None)
        result.append({
            "id": gid,
            "start": g[0]["start"].isoformat(),
            "duration": round(total, 2),
            "duration_text": fmt_dur(total),
            "peaks": group_peaks(g, cache),
            "segments": [{"name": s["name"], "path": s["path"],
                          "start": s["start"].isoformat(),
                          "duration": round(s["duration"], 2)} for s in g],
            "job": job,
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


def cmd_list(a):
    out({"home": str(HOME), "groups": library_groups(),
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
        (USER_TPL / f"{tid}.md").write_text(text)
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


def cmd_hide(a):
    """从列表移除一场录音：整组隐藏，以后插上设备也不再导入。
    本地文件和设备上的原文件都不删，`unhide` 可以恢复。"""
    groups = {g["id"]: g for g in library_groups()}
    g = groups.get(a.group)
    if not g:
        out({"error": f"找不到录音 {a.group}"})
        return 1
    state = load_json(STATE, {"imported": {}})
    keys = [str(Path(s["path"]).relative_to(REC)) for s in g["segments"]]
    state.setdefault("hidden", {})[a.group] = keys
    save_json(STATE, state)
    out({"ok": True, "group": a.group, "segments": len(keys)})
    return 0


def cmd_unhide(a):
    state = load_json(STATE, {"imported": {}})
    removed = (state.get("hidden") or {}).pop(a.group, None)
    save_json(STATE, state)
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
    target = job.dir / ("merged.m4a" if kind == "m4a" else "merged16k.wav")
    if target.exists():
        return target
    lst = job.dir / "concat.txt"
    lst.write_text("".join("file '%s'\n" % s["path"].replace("'", "'\\''")
                           for s in group["segments"]))
    codec = ["-c:a", "aac", "-b:a", "64k"] if kind == "m4a" else ["-ar", "16000", "-c:a", "pcm_s16le"]
    code, _, err = run_cmd(["ffmpeg", "-hide_banner", "-loglevel", "error", "-y", "-f", "concat",
                            "-safe", "0", "-i", str(lst), "-ac", "1", *codec, str(target)])
    if code:
        raise RuntimeError("音频合并失败：" + err.strip()[:300])
    return target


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
    audio = merge_audio(group, job, "m4a")
    stage("upload", "start")
    name = f"Debrief_{group['id']}.m4a"
    up = ["drive", "+upload", "--file", audio.name, "--name", name]
    if a.folder_token:
        up += ["--folder-token", a.folder_token]
    ftoken = lark(*up, cwd=job.dir)["data"]["file_token"]
    stage("upload", "done")
    stage("transcribe", "start", msg="飞书妙记转写中")
    minute = lark("minutes", "+upload", "--file-token", ftoken)["data"]
    job.update(minute_url=minute["minute_url"], minute_token=minute["minute_token"])
    deadline = time.time() + 3 * 3600
    empty_tries = 0
    while True:
        code, so, se = run_cmd(["lark-cli", "minutes", "+detail", "--as", "user",
                                "--minute-tokens", minute["minute_token"], "--transcript",
                                "--output-dir", "minute", "--overwrite"], cwd=job.dir)
        try:
            item = json.loads(so)["data"]["minutes"][0]
        except Exception:
            raise RuntimeError("读取妙记失败：" + (so or se).strip()[:300])
        tf = (item.get("artifacts") or {}).get("transcript_file")
        if tf:
            text = (job.dir / tf).read_text()
            # 妙记刚就绪时逐字稿可能还是空的，多等一会儿再下结论
            if has_speech(text) or empty_tries >= 6:
                return text, minute["minute_url"]
            empty_tries += 1
            stage("transcribe", "progress", msg="等待妙记出逐字稿")
            time.sleep(10)
            continue
        if not item.get("retryable") or time.time() > deadline:
            raise RuntimeError("妙记生成失败：" + str(item.get("error")))
        time.sleep(10)


def asr_local(group, job, a):
    audio = merge_audio(group, job, "wav16k")
    stage("transcribe", "start", msg="本地 whisper 转写中")
    model = os.path.expanduser(a.whisper_model)
    if not Path(model).exists():
        raise RuntimeError(f"找不到 whisper 模型：{model}（可在设置里修改）")
    code, _, err = run_cmd(["whisper-cli", "-m", model, "-l", "zh", "-oj",
                            "-of", str(job.dir / "whisper"), "-f", str(audio)])
    if code:
        raise RuntimeError("whisper 转写失败：" + err.strip()[-300:])
    segs = load_json(job.dir / "whisper.json", {}).get("transcription", [])
    lines = []
    for s in segs:
        t = s["timestamps"]["from"].split(",")[0]
        hh, mm, ss = t.split(":")
        lines.append(f"[{int(hh) * 60 + int(mm):02d}:{ss}] {s['text'].strip()}")
    return "（本地转写，未区分说话人）\n\n" + "\n".join(lines), ""


def run_codex(prompt, job, a):
    o = job.dir / ".codex_out.md"
    o.unlink(missing_ok=True)
    r = subprocess.run(["codex", "exec", "--skip-git-repo-check", "--sandbox", "read-only",
                        "--ephemeral", "-m", a.codex_model,
                        "-c", f"model_reasoning_effort={a.codex_effort}",
                        "-o", str(o), "-"], cwd=job.dir, input=prompt, text=True,
                       capture_output=True, timeout=1800)
    code, err = r.returncode, r.stderr
    if code or not o.exists():
        msg = "\n".join(l for l in err.splitlines() if "ERROR" in l) or err.strip()[-300:]
        raise RuntimeError("Codex 处理失败：" + msg[:400])
    return o.read_text()


def run_local_llm(prompt, job, a):
    req = urllib.request.Request(
        a.local_url.rstrip("/") + "/chat/completions",
        data=json.dumps({"model": a.local_model, "stream": False,
                         "messages": [{"role": "user", "content": prompt}]}).encode(),
        headers={"Content-Type": "application/json"})
    try:
        res = json.load(urllib.request.urlopen(req, timeout=1800))
    except Exception as e:
        raise RuntimeError(f"本地运行时不可用（{a.local_url}）：{e}")
    text = res["choices"][0]["message"]["content"]
    return re.sub(r"<think>.*?</think>", "", text, flags=re.S)


def ai_process(transcript, tpl, group, job, a, stage_id):
    llm = run_codex if a.engine == "codex" else run_local_llm
    start = dt.datetime.fromisoformat(group["start"])
    head = [tpl["prompt"], COMMON_RULES,
            f"补充说明：{a.note}" if a.note else "",
            f"录音时间：{start:%Y-%m-%d %H:%M}　时长：{group['duration_text']}"]
    body = transcript
    # 本地小模型上下文有限：长逐字稿先分段提炼，再按模板汇总
    if a.engine == "local" and len(transcript) > 12000:
        chunks = [transcript[i:i + 8000] for i in range(0, len(transcript), 8000)]
        notes = []
        for i, c in enumerate(chunks, 1):
            stage(stage_id, "progress", msg=f"分段提炼 {i}/{len(chunks)}")
            notes.append(llm("提取以下逐字稿片段的要点，保留关键原话与时间戳，不要编造：\n" + c, job, a))
        body = "\n\n".join(notes)
    prompt = "\n\n".join(filter(None, head + ["逐字稿：\n<<<\n" + body + "\n>>>"]))
    raw = llm(prompt, job, a).strip()
    first, _, rest = raw.partition("\n")
    if first.startswith("TOPIC:"):
        return first[len("TOPIC:"):].strip(" ：:"), rest.strip()
    return "", raw


def publish_doc(job, a, title, text, fname):
    (job.dir / fname).write_text(text)
    if a.no_publish:
        return "file://" + str(job.dir / fname)
    args = ["docs", "+create", "--doc-format", "markdown", "--title", title, "--content", "@" + fname]
    if a.folder_token:
        args += ["--parent-token", a.folder_token]
    return lark(*args, cwd=job.dir)["data"]["document"]["url"]


def cmd_run(a):
    groups = {g["id"]: g for g in library_groups()}
    group = groups.get(a.group)
    if not group:
        out({"error": f"找不到录音 {a.group}"})
        return 1
    tpls = load_templates()
    wanted = [t for t in a.template.split(",") if t in tpls] or [next(iter(tpls))]
    job = Job(group["id"])
    job.update(status="running", asr=a.asr, engine=a.engine, templates=wanted, error=None)
    docs = dict(job.data.get("docs") or {})
    cur = "merge"
    try:
        stage("merge", "start", msg=f"{len(group['segments'])} 段 · {group['duration_text']}")
        tfile = job.dir / f"transcript_{a.asr}.txt"
        minute_url = job.data.get("minute_url", "") if a.asr == "feishu" else ""
        if tfile.exists() and has_speech(tfile.read_text()):  # 换场景/模板重跑：直接复用逐字稿
            transcript = tfile.read_text()
            stage("merge", "done")
            stage("upload", "skip")
            stage("transcribe", "skip", msg="复用已有逐字稿")
        else:
            merge_audio(group, job, "m4a" if a.asr == "feishu" else "wav16k")
            stage("merge", "done")
            cur = "transcribe"
            if a.asr == "feishu":
                transcript, minute_url = asr_feishu(group, job, a)
            else:
                stage("upload", "skip")
                transcript, minute_url = asr_local(group, job, a)
            if not has_speech(transcript):
                raise RuntimeError("没有识别到说话内容，录音可能是静音或离麦克风太远，没有生成文档。")
            tfile.write_text(transcript)
            stage("transcribe", "done")

        start = dt.datetime.fromisoformat(group["start"])
        engine_name = {"codex": "Codex", "local": "本地模型", "none": "未整理"}[a.engine]

        def header(tpl_name):
            meta = [f"录音 {start:%Y-%m-%d %H:%M}", f"时长 {group['duration_text']}",
                    f"{len(group['segments'])} 段", "转写 " + ("飞书妙记" if a.asr == "feishu" else "本地")]
            if tpl_name:
                meta.append(f"模板 {tpl_name}")
            meta.append("整理 " + engine_name)
            return "> " + " · ".join(meta) + (f" · [妙记原文]({minute_url})" if minute_url else "")

        made = []

        def record(tid, name, title, url):
            entry = {"template": tid, "name": name, "title": title, "doc_url": url}
            docs[tid] = entry
            made.append(entry)
            job.update(docs=docs, minute_url=minute_url or None)
            stage("doc:" + tid, "done", title=title, doc_url=url)

        if a.engine == "none":
            cur = "doc:transcript"
            stage(cur, "start", msg="写入飞书文档")
            title = f"{start:%Y-%m-%d} 逐字稿｜{start:%H:%M} 录音"
            url = publish_doc(job, a, title, header(None) + "\n\n## 逐字稿\n\n" + transcript + "\n",
                              "doc_transcript.md")
            record("transcript", "逐字稿", title, url)
        else:
            for tid in wanted:
                tpl = tpls[tid]
                name = tpl.get("name", tid)
                cur = "doc:" + tid
                stage(cur, "start", msg=engine_name + " 整理中")
                topic, body = ai_process(transcript, tpl, group, job, a, cur)
                (job.dir / f"{tid}.md").write_text(body)
                topic = topic or f"{start:%H:%M} 录音"
                title = tpl.get("doc_title", "{date} {topic}").format(date=f"{start:%Y-%m-%d}", topic=topic)
                body = re.sub(r"<(?!/?(?:b|u|i|br)\b)", r"\\<", body)
                stage(cur, "progress", msg="写入飞书文档")
                url = publish_doc(job, a, title, header(name) + "\n\n" + body + "\n", f"doc_{tid}.md")
                record(tid, name, title, url)

        job.update(status="done", title=made[0]["title"], doc_url=made[0]["doc_url"],
                   minute_url=minute_url or None, docs=docs, opened=False,
                   finished=dt.datetime.now().isoformat(timespec="seconds"))
        out({"done": True, "docs": made, "minute_url": minute_url})
        return 0
    except Exception as e:
        job.update(status="failed", error=str(e), failed_stage=cur)
        out({"error": str(e), "stage": cur})
        return 1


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
    p.add_argument("--engine", default="codex", choices=["codex", "local", "none"])
    p.add_argument("--template", default="meeting")
    p.add_argument("--note", default="")
    p.add_argument("--folder-token", default="")
    p.add_argument("--codex-model", default="gpt-6.1-sol")
    p.add_argument("--codex-effort", default="medium")
    p.add_argument("--local-url", default="http://localhost:11434/v1")
    p.add_argument("--local-model", default="qwen3:8b")
    p.add_argument("--whisper-model", default="~/Downloads/ggml-small-q5_1.bin")
    p.add_argument("--no-publish", action="store_true", help="只生成 doc.md，不写飞书（调试用）")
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
    a = ap.parse_args()
    try:
        return {"import": cmd_import, "list": cmd_list, "run": cmd_run, "template": cmd_template,
                "mark-opened": cmd_mark_opened, "stats": cmd_stats, "account": cmd_account,
                "hide": cmd_hide, "unhide": cmd_unhide}[a.cmd](a) or 0
    except Exception as e:
        out({"error": str(e)})
        return 1


if __name__ == "__main__":
    sys.exit(main())
