"""core/debrief.py 的单元测试。

只用 Python 标准库，兼容系统自带的 Python 3.9：

    /usr/bin/python3 -m unittest discover -s tests -v

不联网，不碰 ~/Debrief，不调用真的 ffmpeg、lark-cli、Codex：
每个测试用自己的临时数据目录和临时“设备”，Codex 用一个假的命令代替。
"""
import contextlib
import io
import json
import os
import shutil
import stat
import struct
import sys
import tempfile
import time
import unittest
import wave
from pathlib import Path
from types import SimpleNamespace

ROOT = Path(__file__).resolve().parents[1]

# 导入前先指定数据目录，并预先放好 PATH 缓存，免得导入时去问登录 shell（慢，而且和测试无关）
_IMPORT_HOME = Path(tempfile.mkdtemp(prefix="debrief-test-import-"))
(_IMPORT_HOME / "cache").mkdir(parents=True)
(_IMPORT_HOME / "cache" / "shell_path.txt").write_text(os.environ.get("PATH", "/usr/bin:/bin"))
os.environ["DEBRIEF_HOME"] = str(_IMPORT_HOME)
sys.path.insert(0, str(ROOT / "core"))
import debrief as d  # noqa: E402


# ---------- 造测试用的录音 ----------
def make_wav(path, seconds, rate=8000, amplitude=3000):
    """16 bit 单声道 PCM，内容是方波，峰值不为 0。"""
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    frames = int(seconds * rate)
    sample = struct.pack("<h", amplitude) * 40 + struct.pack("<h", -amplitude) * 40
    data = (sample * (frames // 80 + 1))[: frames * 2]
    with wave.open(str(path), "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(rate)
        w.writeframes(data)
    return path


def make_bwf(path, seconds, rate=48000, header_data_size=None):
    """和 DJI 发射器一样的 BWF：24 bit、fmt 后面跟着 bext 和奇数长度的 PAD 块。"""
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    data = b"\x01\x00\x00" * int(seconds * rate)
    fmt = struct.pack("<HHIIHH", 1, 1, rate, rate * 3, 3, 24)
    chunks = b"fmt " + struct.pack("<I", len(fmt)) + fmt
    chunks += b"bext" + struct.pack("<I", 602) + b"\x00" * 602
    chunks += b"PAD " + struct.pack("<I", 31) + b"\x00" * 31 + b"\x00"  # 奇数长度要补 1 字节
    size = len(data) if header_data_size is None else header_data_size
    chunks += b"data" + struct.pack("<I", size) + data
    path.write_bytes(b"RIFF" + struct.pack("<I", 4 + len(chunks)) + b"WAVE" + chunks)
    return path


def seg_name(tx, mic, stamp, variant="orig"):
    """设备上的文件名，例如 TX01_MIC001_20261201_100000_orig.wav"""
    return f"TX{tx:02d}_MIC{mic:03d}_{stamp}" + (f"_{variant}" if variant else "") + ".wav"


class TempHome(unittest.TestCase):
    """每个测试一个干净的数据目录（~/Debrief 的替身）和一个临时“设备”。"""

    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="debrief-test-"))
        self.home = self.tmp / "home"
        self.vol = self.tmp / "volume"
        self.vol.mkdir()
        self._saved = {k: getattr(d, k) for k in ("HOME", "REC", "JOBS", "USER_TPL", "STATE")}
        d.HOME = self.home
        d.REC, d.JOBS, d.USER_TPL = self.home / "recordings", self.home / "jobs", self.home / "templates"
        d.STATE = self.home / "state.json"

    def tearDown(self):
        for k, v in self._saved.items():
            setattr(d, k, v)
        shutil.rmtree(self.tmp, ignore_errors=True)

    def call(self, fn, args, stdin=None):
        """运行一个子命令函数，返回它输出的最后一行 JSON。"""
        buf = io.StringIO()
        old_stdin = sys.stdin
        if stdin is not None:
            sys.stdin = io.StringIO(stdin)
        try:
            with contextlib.redirect_stdout(buf):
                fn(args)
        finally:
            sys.stdin = old_stdin
        lines = [l for l in buf.getvalue().splitlines() if l.strip()]
        return json.loads(lines[-1]) if lines else None

    def do_import(self, cleanup_days=0):
        return self.call(d.cmd_import, SimpleNamespace(volume=str(self.vol), cleanup_days=cleanup_days))

    def device_file(self, session, name, seconds=2, **kw):
        return make_wav(self.vol / session / name, seconds, **kw)

    def local_names(self, session):
        folder = d.REC / session
        return sorted(p.name for p in folder.glob("*.wav")) if folder.exists() else []


# ---------- 读 WAV ----------
class WavTests(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="debrief-wav-"))

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def test_plain_pcm_duration(self):
        self.assertAlmostEqual(d.wav_duration(make_wav(self.tmp / "a.wav", 2.5)), 2.5, places=3)

    def test_bwf_24bit_with_extra_chunks(self):
        p = make_bwf(self.tmp / "b.wav", 1.0)
        info = d.wav_info(p)
        self.assertEqual(info["bits"], 24)
        self.assertAlmostEqual(d.wav_duration(p), 1.0, places=3)

    def test_header_size_not_written(self):
        # 录音中途断电：头里的 data 长度是 0，按文件实际大小算
        p = make_bwf(self.tmp / "c.wav", 1.5, header_data_size=0)
        self.assertAlmostEqual(d.wav_duration(p), 1.5, places=3)

    def test_not_a_wav(self):
        p = self.tmp / "x.wav"
        p.write_bytes(b"not a wave file")
        self.assertEqual(d.wav_duration(p), 0.0)

    def test_peaks_are_normalised(self):
        peaks = d.wav_peaks(make_wav(self.tmp / "p.wav", 1.0), 4)
        self.assertEqual(len(peaks), 4)
        self.assertTrue(all(0 < v <= 1 for v in peaks))


# ---------- 文件名和小工具 ----------
class NameTests(unittest.TestCase):
    def test_seg_start(self):
        st = d.seg_start("TX01_MIC002_20261201_145712_orig.wav")
        self.assertEqual((st.year, st.month, st.day, st.hour, st.minute, st.second), (2026, 12, 1, 14, 57, 12))
        self.assertIsNone(d.seg_start("random.wav"))

    def test_seg_identity_variants(self):
        base = ("01", "001", "20261201145658", "")
        self.assertEqual(d.seg_identity("TX01_MIC001_20261201_145658_orig.wav"), (base, "orig"))
        self.assertEqual(d.seg_identity("TX01_MIC001_20261201_145658_edit.wav"), (base, "edit"))
        self.assertEqual(d.seg_identity("TX01_MIC001_20261201_145658.wav"), (base, ""))

    def test_seg_identity_collision_copy_is_a_different_recording(self):
        ident, variant = d.seg_identity("TX01_MIC001_20261201_145658_orig_1796000000.wav")
        self.assertEqual(variant, "orig")
        self.assertEqual(ident[3], "1796000000")
        self.assertNotEqual(ident, d.seg_identity("TX01_MIC001_20261201_145658_orig.wav")[0])

    def test_seg_identity_unknown_name(self):
        self.assertEqual(d.seg_identity("hello.wav"), (None, ""))

    def test_fmt_dur(self):
        self.assertEqual(d.fmt_dur(22), "22 秒")
        self.assertEqual(d.fmt_dur(180), "3 分钟")
        self.assertEqual(d.fmt_dur(150), "2 分 30 秒")
        self.assertEqual(d.fmt_dur(3600), "1 小时")
        self.assertEqual(d.fmt_dur(4380), "1 小时 13 分")


class TopicTests(unittest.TestCase):
    def check(self, raw, topic, first_body_line):
        t, body = d.split_topic(raw)
        self.assertEqual(t, topic)
        self.assertEqual(body.splitlines()[0] if body else "", first_body_line)

    def test_plain(self):
        self.check("TOPIC: 排产评审\n## 结论\n好", "排产评审", "## 结论")

    def test_full_width_colon(self):
        self.check("TOPIC：排产评审\n正文", "排产评审", "正文")

    def test_bold(self):
        self.check("**TOPIC:** 排产评审\n正文", "排产评审", "正文")

    def test_heading_and_case(self):
        self.check("# Topic : 排产评审\n正文", "排产评审", "正文")

    def test_code_fence_around_output(self):
        self.check("```markdown\nTOPIC: 排产评审\n## 结论\n```", "排产评审", "## 结论")

    def test_blank_line_before_topic(self):
        self.check("\nTOPIC: 排产评审\n正文", "排产评审", "正文")

    def test_no_topic_keeps_body(self):
        self.check("## 结论\n没有主题行", "", "## 结论")

    def test_topic_only_in_first_lines(self):
        t, body = d.split_topic("a\nb\nc\nTOPIC: 太靠后\n正文")
        self.assertEqual(t, "")
        self.assertIn("TOPIC: 太靠后", body)


class TextTests(unittest.TestCase):
    def test_escape_ai_body(self):
        self.assertEqual(d.escape_md("约 ~3 天，$100，<tag> <b>粗</b>"),
                         "约 \\~3 天，\\$100，\\<tag> <b>粗</b>")

    def test_escape_raw_transcript(self):
        out = d.escape_md("# 不是标题\n- 不是列表\n*重点* [1]", raw=True)
        self.assertEqual(out.splitlines(), ["\\# 不是标题", "\\- 不是列表", "\\*重点\\* \\[1\\]"])

    def test_has_speech(self):
        header = "2026-12-01 15:49:29|22s\n\nKeywords:\n测试音频\n\n"
        self.assertTrue(d.has_speech(header + "黄鸣 00:00:02.670\n这是一段测试音频，这是测试功能。"))
        self.assertFalse(d.has_speech(header))
        self.assertFalse(d.has_speech("（本地转写，未区分说话人）\n\n[00:00] 字幕由 Amara 社区提供"))

    def test_lark_error_text(self):
        self.assertIn("lark-cli auth login", d.lark_error_text("error: access token expired"))
        self.assertIn("网络", d.lark_error_text("dial tcp: i/o timeout"))
        self.assertTrue(d.lark_error_text("something else").startswith("飞书调用失败"))


# ---------- 从设备导入 ----------
SESSION = "TX_MIC001_20261201_100000"


class ImportTests(TempHome):
    def test_import_then_skip(self):
        self.device_file(SESSION, seg_name(1, 1, "20261201_100001"))
        self.device_file(SESSION, seg_name(1, 2, "20261201_100030"))
        first = self.do_import()
        self.assertEqual((first["imported"], first["skipped"]), (2, 0))
        second = self.do_import()
        self.assertEqual((second["imported"], second["skipped"]), (0, 2))
        self.assertEqual(len(self.local_names(SESSION)), 2)

    def test_prefers_orig_and_counts_unknown(self):
        self.device_file(SESSION, seg_name(1, 1, "20261201_100001", "orig"))
        self.device_file(SESSION, seg_name(1, 1, "20261201_100001", "edit"))
        self.device_file(SESSION, "random_name.wav")
        res = self.do_import()
        self.assertEqual(res["imported"], 1)
        self.assertEqual(res["unknown"], 1)
        self.assertEqual(self.local_names(SESSION), [seg_name(1, 1, "20261201_100001", "orig")])

    def test_files_in_device_root(self):
        # 蓝牙直连手机录的 TX00 文件可能直接放在设备根目录
        make_wav(self.vol / seg_name(0, 1, "20261201_090000"), 2)
        self.assertEqual(self.do_import()["imported"], 1)
        self.assertEqual(len(self.local_names(d.ROOT_SESSION)), 1)

    def test_edit_not_reimported_after_orig_cleaned_from_device(self):
        orig = self.device_file(SESSION, seg_name(1, 1, "20261201_100001", "orig"))
        self.device_file(SESSION, seg_name(1, 1, "20261201_100001", "edit"), amplitude=1234)
        self.do_import()
        orig.unlink()  # 清理设备后，设备上只剩处理后的那份
        res = self.do_import()
        self.assertEqual(res["imported"], 0)
        self.assertEqual(self.local_names(SESSION), [seg_name(1, 1, "20261201_100001", "orig")])

    def test_hidden_recording_not_imported(self):
        name = seg_name(1, 1, "20261201_100001")
        self.device_file(SESSION, name)
        self.home.mkdir(parents=True, exist_ok=True)
        d.STATE.write_text(json.dumps({"imported": {}, "hidden": {"g": [f"{SESSION}/{name}"]}}))
        self.assertEqual(self.do_import()["imported"], 0)
        self.assertEqual(self.local_names(SESSION), [])

    def age_import_records(self, days):
        state = json.loads(d.STATE.read_text())
        for rec in state["imported"].values():
            rec["at"] = time.time() - days * 86400
        d.STATE.write_text(json.dumps(state))

    def test_cleanup_only_after_days(self):
        src = self.device_file(SESSION, seg_name(1, 1, "20261201_100001"))
        self.do_import(cleanup_days=7)
        self.assertTrue(src.exists(), "刚导入的不能马上删")
        self.age_import_records(8)
        res = self.do_import(cleanup_days=7)
        self.assertEqual(res["cleaned"], 1)
        self.assertFalse(src.exists())
        self.assertFalse((self.vol / SESSION).exists(), "清空的设备文件夹也一起删掉")
        self.assertEqual(len(self.local_names(SESSION)), 1, "本机那份必须还在")

    def test_cleanup_never_deletes_when_content_differs(self):
        name = seg_name(1, 1, "20261201_100001")
        src = self.device_file(SESSION, name, amplitude=1000)
        self.do_import()
        self.age_import_records(8)
        # 设备时钟重复：同名、同大小，但内容不同
        make_wav(src, 2, amplitude=2000)
        res = self.do_import(cleanup_days=7)
        self.assertEqual(res["cleaned"], 0)
        self.assertTrue(src.exists())
        self.assertEqual(res["imported"], 1, "内容不同要另存一份")
        names = self.local_names(SESSION)
        self.assertEqual(len(names), 2)
        self.assertIn(name, names)

    def test_unreadable_volume(self):
        res = self.call(d.cmd_import, SimpleNamespace(volume=str(self.tmp / "missing"), cleanup_days=0))
        self.assertIn("error", res)


# ---------- 文件在哪（右键“在访达中显示”）----------
class LocateTests(TempHome):
    def locate(self, volumes=None):
        groups = d.library_groups()
        self.assertEqual(len(groups), 1)
        args = SimpleNamespace(group=groups[0]["id"], volume=volumes)
        return self.call(d.cmd_locate, args)

    def test_local_and_device(self):
        a = self.device_file(SESSION, seg_name(1, 1, "20261201_100001"))
        b = self.device_file(SESSION, seg_name(1, 2, "20261201_100030"))
        self.do_import()
        res = self.locate([str(self.vol)])
        self.assertEqual(len(res["local"]), 2)
        self.assertTrue(all(Path(p).parent == d.REC / SESSION for p in res["local"]))
        self.assertEqual(sorted(res["device"]), sorted([str(a), str(b)]))

    def test_no_device_connected(self):
        self.device_file(SESSION, seg_name(1, 1, "20261201_100001"))
        self.do_import()
        res = self.locate(None)
        self.assertEqual(len(res["local"]), 1)
        self.assertEqual(res["device"], [])

    def test_device_root_files(self):
        src = make_wav(self.vol / seg_name(0, 1, "20261201_090000"), 2)
        self.do_import()
        self.assertEqual(self.locate([str(self.vol)])["device"], [str(src)])

    def test_cleaned_from_device(self):
        src = self.device_file(SESSION, seg_name(1, 1, "20261201_100001"))
        self.do_import()
        src.unlink()
        res = self.locate([str(self.vol)])
        self.assertEqual(len(res["local"]), 1)
        self.assertEqual(res["device"], [])

    def test_only_edit_left_on_device(self):
        orig = self.device_file(SESSION, seg_name(1, 1, "20261201_100001", "orig"))
        self.do_import()
        orig.unlink()
        edit = self.device_file(SESSION, seg_name(1, 1, "20261201_100001", "edit"))
        self.assertEqual(self.locate([str(self.vol)])["device"], [str(edit)])

    def test_collision_copy_maps_back_to_device_name(self):
        # 设备时钟重复：同名不同内容，本机另存成带后缀的文件名，设备上还是原名
        name = seg_name(1, 1, "20261201_100001")
        src = self.device_file(SESSION, name, amplitude=1000)
        self.do_import()
        shutil.rmtree(d.REC)  # 只留第二次导入的那份，便于单独定位
        d.STATE.unlink()
        self.do_import()
        stored = self.local_names(SESSION)
        self.assertEqual(stored, [name])
        # 模拟另存：把本机文件改名，导入记录指向新名字
        renamed = d.REC / SESSION / name.replace(".wav", "_1796000000.wav")
        (d.REC / SESSION / name).rename(renamed)
        state = json.loads(d.STATE.read_text())
        state["imported"][f"{SESSION}/{name}"]["stored"] = renamed.name
        d.STATE.write_text(json.dumps(state))
        res = self.locate([str(self.vol)])
        self.assertEqual(res["local"], [str(renamed)])
        self.assertEqual(res["device"], [str(src)])


# ---------- 本地录音库分组 ----------
class LibraryTests(TempHome):
    def local(self, name, seconds, session=SESSION, **kw):
        return make_wav(d.REC / session / name, seconds, **kw)

    def test_groups_by_gap(self):
        self.local(seg_name(1, 1, "20261201_100000"), 60)
        self.local(seg_name(1, 2, "20261201_100500"), 30)   # 前一段结束后 4 分钟：同一场
        self.local(seg_name(1, 3, "20261201_103000"), 30)   # 隔了 20 多分钟：另一场
        groups = d.library_groups()
        self.assertEqual([g["id"] for g in groups], ["20261201_103000", "20261201_100000"])
        self.assertEqual(len(groups[1]["segments"]), 2)
        self.assertAlmostEqual(groups[1]["duration"], 90, places=1)

    def test_orig_and_edit_count_once(self):
        self.local(seg_name(1, 1, "20261201_100000", "orig"), 10)
        self.local(seg_name(1, 1, "20261201_100000", "edit"), 10, amplitude=1234)
        groups = d.library_groups()
        self.assertEqual(len(groups), 1)
        self.assertEqual([s["name"] for s in groups[0]["segments"]],
                         [seg_name(1, 1, "20261201_100000", "orig")])
        self.assertAlmostEqual(groups[0]["duration"], 10, places=1)

    def test_plain_preferred_over_edit(self):
        # 文件名排序时 _edit 排在不带后缀的后面：必须按版本优先级选，不能“后来的覆盖前面的”
        self.local(seg_name(1, 1, "20261201_100000", ""), 10)
        self.local(seg_name(1, 1, "20261201_100000", "edit"), 10, amplitude=1234)
        segs = d.library_groups()[0]["segments"]
        self.assertEqual([s["name"] for s in segs], [seg_name(1, 1, "20261201_100000", "")])

    def test_collision_copy_is_kept(self):
        self.local(seg_name(1, 1, "20261201_100000", "orig"), 10)
        self.local("TX01_MIC001_20261201_100000_orig_1796000000.wav", 10, amplitude=999)
        segs = d.library_groups()[0]["segments"]
        self.assertEqual(len(segs), 2)

    def test_hidden_segments_left_out(self):
        name = seg_name(1, 1, "20261201_100000")
        self.local(name, 10)
        self.home.mkdir(parents=True, exist_ok=True)
        d.STATE.write_text(json.dumps({"imported": {}, "hidden": {"g": [f"{SESSION}/{name}"]}}))
        self.assertEqual(d.library_groups(), [])

    def test_fingerprint_changes_when_segment_added(self):
        self.local(seg_name(1, 1, "20261201_100000"), 10)
        before = d.library_groups()[0]["fingerprint"]
        self.local(seg_name(1, 2, "20261201_100100"), 10)
        self.assertNotEqual(d.library_groups()[0]["fingerprint"], before)


# ---------- 模板 ----------
class TemplateTests(TempHome):
    def test_builtin_templates_are_complete(self):
        tpls = d.load_templates()
        for tid in ("meeting", "interview", "verbatim", "requirements"):
            self.assertIn(tid, tpls)
            t = tpls[tid]
            self.assertTrue(t.get("name"))
            self.assertTrue(t.get("prompt"))
            self.assertIn("{date}", t.get("doc_title", ""))
            self.assertTrue(t["builtin"] and not t["modified"])

    def test_user_file_overrides_builtin(self):
        d.USER_TPL.mkdir(parents=True)
        (d.USER_TPL / "meeting.md").write_text("---\nid: meeting\nname: 我的纪要\n---\n只写结论。\n")
        t = d.load_templates()["meeting"]
        self.assertEqual(t["name"], "我的纪要")
        self.assertEqual(t["prompt"], "只写结论。")
        self.assertTrue(t["modified"])

    def test_save_sanitises_id(self):
        res = self.call(d.cmd_template, SimpleNamespace(action="save", id=None),
                        stdin=json.dumps({"id": "../../evil x", "name": "周会", "prompt": "写周会"}))
        self.assertEqual(res["id"], "evilx")
        self.assertTrue((d.USER_TPL / "evilx.md").exists())
        self.assertEqual([p.name for p in self.tmp.rglob("*.md")], ["evilx.md"])
        self.assertTrue(d.load_templates()["evilx"]["custom"])


# ---------- Codex 调用（用假命令） ----------
FAKE_CODEX = r"""#!/bin/sh
if [ "$1" = "features" ]; then
  printf 'shell_tool    stable  true\nplugins       stable  true\napps          stable  true\n'
  exit 0
fi
printf '%s\n' "$@" > "$FAKE_DIR/args"
pwd > "$FAKE_DIR/cwd"
cat > "$FAKE_DIR/stdin"
if [ -n "$FAKE_FAIL" ]; then echo "ERROR: $FAKE_FAIL" >&2; exit 1; fi
out=""; prev=""
for x in "$@"; do [ "$prev" = "-o" ] && out="$x"; prev="$x"; done
printf 'TOPIC: 测试\n正文\n' > "$out"
"""


class CodexTests(TempHome):
    def setUp(self):
        super().setUp()
        self.bin = self.tmp / "bin"
        self.bin.mkdir()
        codex = self.bin / "codex"
        codex.write_text(FAKE_CODEX)
        codex.chmod(codex.stat().st_mode | stat.S_IEXEC)
        self._env = {k: os.environ.get(k) for k in ("PATH", "FAKE_DIR", "FAKE_FAIL")}
        os.environ["PATH"] = f"{self.bin}:{os.environ['PATH']}"
        os.environ["FAKE_DIR"] = str(self.tmp)
        os.environ.pop("FAKE_FAIL", None)
        d._codex_features = None
        self.job = SimpleNamespace(dir=self.tmp / "job")
        self.job.dir.mkdir()

    def tearDown(self):
        for k, v in self._env.items():
            if v is None:
                os.environ.pop(k, None)
            else:
                os.environ[k] = v
        d._codex_features = None
        super().tearDown()

    def args(self):
        return (self.tmp / "args").read_text().splitlines()

    def test_locked_down_invocation(self):
        out = d.run_codex("整理这段逐字稿", self.job, SimpleNamespace(codex_model="", codex_effort="low"))
        self.assertEqual(out.strip(), "TOPIC: 测试\n正文")
        args = self.args()
        for flag in ("--ignore-user-config", "--ignore-rules", "--ephemeral", "--skip-git-repo-check"):
            self.assertIn(flag, args)
        self.assertEqual(args[args.index("--sandbox") + 1], "read-only")
        self.assertNotIn("-m", args, "模型留空时用 Codex 自带的默认模型")
        self.assertEqual((self.tmp / "stdin").read_text(), "整理这段逐字稿")

    def test_only_known_features_are_disabled(self):
        d.run_codex("x", self.job, SimpleNamespace(codex_model="", codex_effort="low"))
        disabled = [a for prev, a in zip(self.args(), self.args()[1:]) if prev == "--disable"]
        self.assertEqual(sorted(disabled), ["apps", "plugins", "shell_tool"])

    def test_runs_in_an_empty_temp_dir(self):
        d.run_codex("x", self.job, SimpleNamespace(codex_model="", codex_effort="low"))
        cwd = Path((self.tmp / "cwd").read_text().strip()).resolve()
        self.assertNotEqual(cwd, self.job.dir.resolve())
        self.assertIn("debrief-codex-", cwd.name)
        self.assertFalse(cwd.exists(), "用完的临时目录要删掉")

    def test_model_passed_when_set(self):
        d.run_codex("x", self.job, SimpleNamespace(codex_model="gpt-test", codex_effort="medium"))
        args = self.args()
        self.assertEqual(args[args.index("-m") + 1], "gpt-test")
        self.assertIn("model_reasoning_effort=medium", args)

    def test_unsupported_model_points_to_settings(self):
        os.environ["FAKE_FAIL"] = "The model is not supported when using Codex with a ChatGPT account."
        with self.assertRaises(RuntimeError) as cm:
            d.run_codex("x", self.job, SimpleNamespace(codex_model="gpt-x", codex_effort="low"))
        self.assertIn("设置", str(cm.exception))



# ---------- Codex 额度（用假的 codex app-server） ----------
# ---------- Cursor 调用（用假命令） ----------
FAKE_CURSOR = r"""#!/bin/sh
if [ "$1" = "status" ]; then
  printf '{"status":"ok","isAuthenticated":%s}\n' "${FAKE_AUTHED:-true}"
  exit 0
fi
printf '%s\n' "$@" > "$FAKE_DIR/args"
pwd > "$FAKE_DIR/cwd"
cat > "$FAKE_DIR/stdin"
ws=""; prev=""
for x in "$@"; do [ "$prev" = "--workspace" ] && ws="$x"; prev="$x"; done
cp "$ws/.cursor/cli.json" "$FAKE_DIR/cli.json" 2>/dev/null
if [ -n "$FAKE_FAIL" ]; then echo "$FAKE_FAIL" >&2; exit 1; fi
printf 'TOPIC: 测试\n正文\n'
"""


class CursorEngineTests(TempHome):
    def setUp(self):
        super().setUp()
        self.bin = self.tmp / "bin"
        self.bin.mkdir()
        agent = self.bin / "cursor-agent"
        agent.write_text(FAKE_CURSOR)
        agent.chmod(agent.stat().st_mode | stat.S_IEXEC)
        self._env = {k: os.environ.get(k) for k in ("PATH", "FAKE_DIR", "FAKE_FAIL", "FAKE_AUTHED")}
        os.environ["PATH"] = f"{self.bin}:{os.environ['PATH']}"
        os.environ["FAKE_DIR"] = str(self.tmp)
        os.environ.pop("FAKE_FAIL", None)
        os.environ.pop("FAKE_AUTHED", None)
        self.job = SimpleNamespace(dir=self.tmp / "job")
        self.job.dir.mkdir()

    def tearDown(self):
        for k, v in self._env.items():
            if v is None:
                os.environ.pop(k, None)
            else:
                os.environ[k] = v
        super().tearDown()

    def args(self):
        return (self.tmp / "args").read_text().splitlines()

    def test_read_only_invocation(self):
        out = d.run_cursor("整理这段逐字稿", self.job, SimpleNamespace(cursor_model=""))
        self.assertEqual(out.strip(), "TOPIC: 测试\n正文")
        args = self.args()
        self.assertIn("-p", args)
        self.assertEqual(args[args.index("--mode") + 1], "ask")
        self.assertEqual(args[args.index("--sandbox") + 1], "enabled")
        self.assertEqual(args[args.index("--model") + 1], "auto", "模型留空时用 Auto")
        self.assertEqual((self.tmp / "stdin").read_text(), "整理这段逐字稿")

    def test_tools_denied_in_empty_temp_dir(self):
        d.run_cursor("x", self.job, SimpleNamespace(cursor_model=""))
        cwd = Path((self.tmp / "cwd").read_text().strip()).resolve()
        self.assertIn("debrief-cursor-", cwd.name)
        self.assertFalse(cwd.exists(), "用完的临时目录要删掉")
        deny = json.loads((self.tmp / "cli.json").read_text())["permissions"]["deny"]
        for rule in ("Read(/**)", "Write(/**)", "Shell(*)", "WebFetch(*)", "Mcp(*:*)"):
            self.assertIn(rule, deny)

    def test_model_passed_when_set(self):
        d.run_cursor("x", self.job, SimpleNamespace(cursor_model="gpt-5.3-codex"))
        args = self.args()
        self.assertEqual(args[args.index("--model") + 1], "gpt-5.3-codex")

    def test_model_not_in_plan_points_to_settings(self):
        os.environ["FAKE_FAIL"] = ("ActionRequiredError: Gemini 4 Neon is not included in your weekly usage "
                                   "Buy credits or switch to a Grok model to continue.")
        with self.assertRaises(RuntimeError) as cm:
            d.run_cursor("x", self.job, SimpleNamespace(cursor_model="gemini-4-neon"))
        self.assertIn("设置 › 服务 › Cursor", str(cm.exception))

    def test_not_logged_in(self):
        os.environ["FAKE_FAIL"] = "Error: Not authenticated. Run agent login."
        with self.assertRaises(RuntimeError) as cm:
            d.run_cursor("x", self.job, SimpleNamespace(cursor_model=""))
        self.assertIn("cursor-agent login", str(cm.exception))

    def test_doctor_checks_login(self):
        a = SimpleNamespace(asr="feishu", engine="cursor", local_url="", whisper_model="")
        item = next(i for i in self.call(d.cmd_doctor, a)["items"] if i["id"] == "cursor")
        self.assertTrue(item["ok"])
        os.environ["FAKE_AUTHED"] = "false"
        item = next(i for i in self.call(d.cmd_doctor, a)["items"] if i["id"] == "cursor")
        self.assertFalse(item["ok"])
        self.assertIn("cursor-agent login", item["fix"])


FAKE_APP_SERVER = r"""#!/bin/sh
[ "$1" = "app-server" ] || exit 1
while IFS= read -r line; do
  case "$line" in
    *'"id": 2'*) printf '%s\n' "$FAKE_QUOTA" ;;
  esac
done
"""

QUOTA_OK = json.dumps({"id": 2, "result": {"ordinaryUsageAllowed": True, "rateLimits": {
    "primary": {"usedPercent": 95, "windowDurationMins": 10080, "resetsAt": 1796210983},
    "credits": {"hasCredits": True, "unlimited": False, "balance": "44917.95"},
    "planType": "pro", "rateLimitReachedType": None}}})


class CodexQuotaTests(TempHome):
    def setUp(self):
        super().setUp()
        self.bin = self.tmp / "bin"
        self.bin.mkdir()
        codex = self.bin / "codex"
        codex.write_text(FAKE_APP_SERVER)
        codex.chmod(codex.stat().st_mode | stat.S_IEXEC)
        self._env = {k: os.environ.get(k) for k in ("PATH", "FAKE_QUOTA")}
        os.environ["PATH"] = f"{self.bin}:{os.environ['PATH']}"
        os.environ["FAKE_QUOTA"] = QUOTA_OK

    def tearDown(self):
        for k, v in self._env.items():
            if v is None:
                os.environ.pop(k, None)
            else:
                os.environ[k] = v
        super().tearDown()

    def quota(self, fresh=False):
        return self.call(d.cmd_usage, SimpleNamespace(service="codex", fresh=fresh))

    def test_reads_usage_reset_and_credits(self):
        q = self.quota(fresh=True)
        self.assertTrue(q["ok"])
        self.assertEqual(q["used_percent"], 95)
        self.assertEqual(q["window_minutes"], 10080)
        self.assertEqual(q["resets_at"], 1796210983)
        self.assertEqual(q["credits_balance"], "44917.95")
        self.assertTrue(q["has_credits"])
        self.assertTrue(q["usage_allowed"])
        self.assertEqual(q["service"], "codex")

    def test_cached_for_a_few_minutes(self):
        self.quota(fresh=True)
        os.environ["FAKE_QUOTA"] = json.dumps({"id": 2, "result": {"rateLimits": {
            "primary": {"usedPercent": 10, "windowDurationMins": 10080, "resetsAt": 1}}}})
        self.assertEqual(self.quota()["used_percent"], 95, "5 分钟内直接用缓存")
        self.assertEqual(self.quota(fresh=True)["used_percent"], 10, "--fresh 重新查")

    def test_unreadable_quota_is_not_ok(self):
        os.environ["FAKE_QUOTA"] = json.dumps({"id": 2, "result": {}})
        q = self.quota(fresh=True)
        self.assertFalse(q["ok"])
        self.assertIn("Codex", q["error"])


# Cursor 的两个接口实际返回的样子（2026-12，Ultra 套餐，每周额度）
CURSOR_USAGE = {"billingCycleStart": "1796118134138", "billingCycleEnd": "1796722934138",
                "planUsage": {"remainingBonus": False, "autoPercentUsed": 0.4332520985648524,
                              "totalPercentUsed": 0.4332520985648524},
                "spendLimitUsage": {"limitType": "user"}, "enabled": True}
CURSOR_PLAN = {"planInfo": {"planName": "Ultra", "billingCycleEnd": "1796895735846",
                            "includedUsagePeriod": "INCLUDED_USAGE_PERIOD_WEEKLY",
                            "includedUsageResetsAt": "1796722934138"}}


class CursorUsageTests(TempHome):
    def setUp(self):
        super().setUp()
        self._saved_fns = (d.cursor_token, d.cursor_rpc)
        self.calls = 0
        self.usage = dict(CURSOR_USAGE)
        d.cursor_token = lambda: "a.b.c"

        def rpc(method, token, timeout=15):
            self.calls += 1
            return self.usage if method == "GetCurrentPeriodUsage" else CURSOR_PLAN
        d.cursor_rpc = rpc

    def tearDown(self):
        d.cursor_token, d.cursor_rpc = self._saved_fns
        super().tearDown()

    def usage_cmd(self, fresh=False):
        return self.call(d.cmd_usage, SimpleNamespace(service="cursor", fresh=fresh))

    def test_weekly_plan(self):
        u = self.usage_cmd(fresh=True)
        self.assertTrue(u["ok"])
        self.assertEqual(u["service"], "cursor")
        self.assertEqual(u["used_percent"], 0.43)
        self.assertEqual(u["window_minutes"], 10080)
        self.assertAlmostEqual(u["resets_at"], 1796722934.138)
        self.assertEqual(u["plan"], "Ultra")
        self.assertFalse(u["has_credits"])
        self.assertIsNone(u["reached"])

    def test_window_from_billing_cycle_when_plan_unknown(self):
        u = d.parse_cursor_usage(CURSOR_USAGE, {})
        self.assertEqual(u["window_minutes"], 10080)
        self.assertAlmostEqual(u["resets_at"], 1796722934.138)

    def test_used_up_with_on_demand(self):
        usage = dict(CURSOR_USAGE, planUsage={"totalPercentUsed": 100},
                     spendLimitUsage={"individualLimit": 5000, "individualRemaining": 1234})
        u = d.parse_cursor_usage(usage, CURSOR_PLAN)
        self.assertEqual(u["reached"], "plan")
        self.assertTrue(u["has_credits"])
        self.assertEqual(u["credits_balance"], "12.34")

    def test_not_logged_in(self):
        d.cursor_token = lambda: None
        u = self.usage_cmd(fresh=True)
        self.assertFalse(u["ok"])
        self.assertIn("cursor-agent", u["error"])

    def test_unknown_shape_is_not_ok(self):
        self.usage = {"planUsage": {}}
        self.assertFalse(self.usage_cmd(fresh=True)["ok"])

    def test_cached_and_errors_not_cached(self):
        self.usage_cmd(fresh=True)
        self.assertEqual(self.calls, 2)
        self.usage_cmd()
        self.assertEqual(self.calls, 2, "5 分钟内直接用缓存")
        d.cursor_token = lambda: None
        self.assertFalse(self.usage_cmd(fresh=True)["ok"])
        self.assertTrue(self.usage_cmd()["ok"], "查失败的结果不覆盖缓存")


if __name__ == "__main__":
    unittest.main()
