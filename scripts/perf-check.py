"""门禁：输入逻辑、识别结果和存档逐笔比对，以及 perf/thresholds.json 里的性能和准确率指标。

用法：python3 scripts/perf-check.py [--record] [--full]
- 不带参数：检测并打印，超标且没有有效放行记录时退出码为 1。约一分半，识别没变时约一分钟。
- --record：把这次结果追加到 perf/history.jsonl（提交新功能前用，和功能一起提交）。
- --full：识别没变也重新比对。

识别比对的结果只由识别代码、词表、评测数据和编译器决定。这些和上次通过时完全相同，就沿用上次的结果
（存在 ~/Library/Caches/SwipeBoard-perf-check，各个 worktree 共用）。

真实数据准确率（阈值里标了 "requires": "eval_data" 的指标）用仓库外的评测数据文件夹：
$SWIPEBOARD_EVAL_DIR，没设时 ~/Working Bench/SwipeBoard-data（见 docs/development.md“评测数据”）。
默认目录不存在时标成“未测”，只比合成轨迹。

放行（perf/waivers.json）：超标但有正当理由时，加一条
  {"metric": "指标名", "allow": 放宽到的值, "reason": "理由", "expires": "YYYY-MM-DD"}
理由为空、到期日不是合法日期或已过期、或实测值超过 allow，都不算放行。
"""
import datetime
import glob
import hashlib
import json
import os
import platform
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
os.chdir(ROOT)
CHECK, APP = ".build/release/swipecheck", ".build/release/SwipeBoard"
# SwipeCore 里和识别无关的文件。新文件默认算有关，宁可多比一次。
UNRELATED = {"InputController", "DirectChinese", "ChineseMemory", "ChinesePrediction", "ChineseRanking", "ChineseTable",
             "Fling", "ImplicitLabeler", "LexiconStartupNotice", "SplitPinyinLearning"}


def start(cmd):
    """低优先级跑，结束后用 finish 取输出。"""
    return cmd, subprocess.Popen(["nice", "-n", "10"] + cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)


def finish(job):
    cmd, p = job
    out = p.communicate()[0]
    if p.returncode != 0:
        print("\n".join(l for l in out.splitlines() if "FAIL" in l) or out[-3000:])
        sys.exit(f"没通过：{' '.join(cmd)}")
    return out


def decoder_inputs(eval_dir):
    files = [f for f in glob.glob("Sources/SwipeCore/**/*.swift", recursive=True) if os.path.basename(f)[:-6] not in UNRELATED]
    files += [f"Sources/swipecheck/{n}.swift" for n in ("main", "DecoderCheck", "ReplayEval", "PerfCheck")]
    files += ["Package.swift", "perf/decoder-golden.json", "perf/replay-digests.json"] + glob.glob("Resources/*.txt") + glob.glob("perf/synthetic-words-*.txt")
    if eval_dir:
        # 和 loadSessions 读的一样：目录里全部 .jsonl，包括隐藏文件。缺目录或文件就报错。
        files += [f"{eval_dir}/{part}/{f}" for part in ("user/train", "user/test") for f in os.listdir(f"{eval_dir}/{part}") if f.endswith(".jsonl")]
        files += [f"{eval_dir}/futo/{f}.jsonl" for f in ("futo-dev-1000", "futo-test-3000")]
    h = hashlib.sha256((platform.mac_ver()[0] + subprocess.check_output(["swift", "--version"], text=True, stderr=subprocess.DEVNULL)).encode())
    for f in sorted(files):
        h.update(f.encode() + b"\0" + hashlib.sha256(open(f, "rb").read()).digest())
    return h.hexdigest()


def cached(path, needed):
    """上次的结果。读不出、缺指标或数字不合理就当没有，重新比对。"""
    try:
        m = json.load(open(path))
        return m if set(m) == needed and all(0 <= v <= 100 for v in m.values()) else None
    except (OSError, ValueError, TypeError, AttributeError):
        return None


print("编译……", flush=True)
build = subprocess.run(["nice", "-n", "10", "swift", "build", "-c", "release", "-j", os.environ.get("SWIPEBOARD_JOBS", "4")], capture_output=True, text=True)
if build.returncode != 0:
    sys.exit(build.stdout[-3000:] + "\n编译失败")

eval_dir = os.environ.get("SWIPEBOARD_EVAL_DIR", os.path.expanduser("~/Working Bench/SwipeBoard-data"))
have_data = "SWIPEBOARD_EVAL_DIR" in os.environ or os.path.lexists(eval_dir)

with tempfile.TemporaryDirectory() as tmp:
    print("输入逻辑……", flush=True)
    os.environ["SWIPEBOARD_LEXICON"] = f"{tmp}/words.json"
    outs = [finish(j) for j in [start([CHECK]), start([APP, "--check-logic"])]]
    counts = [sum(l.startswith("  ok") for l in out.splitlines()) for out in outs]
    if 0 in counts or any("FAIL" in out for out in outs):
        sys.exit("有一组输入逻辑检查没有执行任何一项，或有失败")
    oks = sum(counts)
    print(f"  {oks} 项全部通过")
    metrics = {"logic_checks": oks}

    if not have_data:
        print(f"找不到评测数据（{eval_dir}），真实轨迹不测")
    cache = os.path.expanduser(f"~/Library/Caches/SwipeBoard-perf-check/{decoder_inputs(eval_dir if have_data else None)}.json")
    needed = {n for n, t in json.load(open("perf/thresholds.json"))["metrics"].items() if t.get("requires") == "eval_data"} if have_data else set()
    decoder = None if "--full" in sys.argv else cached(cache, needed)
    if decoder is not None:
        print("识别比对：识别代码、词表和数据都没变，沿用上次通过的结果")
    else:
        print("识别比对……", flush=True)
        out = finish(start([CHECK, "--decoder-check"] + ([eval_dir] if have_data else []) + ["--json", f"{tmp}/decoder.json"]))
        print("\n".join("  " + l for l in out.splitlines() if "存档" in l))
        decoder = json.load(open(f"{tmp}/decoder.json"))
        os.makedirs(os.path.dirname(cache), exist_ok=True)
        with open(f"{cache}.{os.getpid()}", "w") as f:
            json.dump(decoder, f)
        os.replace(f.name, cache)
    metrics.update(decoder)

    # 测速单独跑，不和别的抢。
    for name, cmd in (("识别耗时和内存", [CHECK, "--perf", "--json"]), ("重画耗时", [APP, "--bench-draw"])):
        print(f"{name}……", flush=True)
        r = subprocess.run(cmd + [f"{tmp}/speed.json"], capture_output=True, text=True)
        if r.returncode != 0:
            sys.exit(r.stdout[-3000:] + r.stderr[-3000:] + f"\n命令失败：{' '.join(cmd)}")
        metrics.update(json.load(open(f"{tmp}/speed.json")))

thresholds = json.load(open("perf/thresholds.json"))["metrics"]
waivers = json.load(open("perf/waivers.json"))
today = datetime.date.today()


def waiver_valid(w):
    """理由非空、到期日是合法日期且没过期。"""
    if not str(w.get("reason", "")).strip():
        return False
    try:
        return datetime.date.fromisoformat(str(w.get("expires", ""))) >= today
    except ValueError:
        return False


history = [json.loads(l) for l in open("perf/history.jsonl") if l.strip()]
last = history[-1]["metrics"] if history else {}

failed = []
skipped = []
print(f"\n{'指标':<20}{'本次':>9}{'阈值':>12}{'上次':>9}  结果")
for name, t in thresholds.items():
    v = metrics.get(name)
    if t.get("requires") == "eval_data" and not have_data:
        skipped.append(name)
        print(f"{name:<20}{'未测':>9}  （没有评测数据）")
        continue
    # 缺失、不是数、或负数（测量失败时 swipecheck 输出 -1）都算没测到，不能当成达标。
    if not isinstance(v, (int, float)) or v != v or v < 0:
        failed.append(name)
        print(f"{name:<20}{'没测到':>9}  （值 {v!r}）")
        continue
    bound = f"≤{t['max']}" if "max" in t else f"≥{t['min']}"
    bad = v > t["max"] if "max" in t else v < t["min"]
    status = "OK"
    if bad:
        w = next((w for w in waivers if w.get("metric") == name and waiver_valid(w)
                  and (v <= w["allow"] if "max" in t else v >= w["allow"])), None)
        if w:
            status = f"放行（{w['reason']}，到 {w['expires']}）"
        else:
            status = "超标"
            failed.append(name)
    prev = last.get(name)
    prev_s = f"{prev:.1f}" if isinstance(prev, (int, float)) else "-"
    print(f"{name:<20}{v:>9.1f}{bound:>12}{prev_s:>9}  {status}")

commit = subprocess.run(["git", "rev-parse", "--short", "HEAD"], capture_output=True, text=True).stdout.strip()
dirty = bool(subprocess.run(["git", "status", "--porcelain"], capture_output=True, text=True).stdout.strip())
if "--record" in sys.argv:
    entry = {"date": datetime.datetime.now().isoformat(timespec="seconds"), "base_commit": commit,
             "uncommitted_changes": dirty, "passed": not failed, "skipped": skipped, "metrics": metrics}
    with open("perf/history.jsonl", "a") as f:
        f.write(json.dumps(entry, ensure_ascii=False, sort_keys=True) + "\n")
    print("\n已追加到 perf/history.jsonl")

if failed:
    sys.exit(f"\n未通过：{', '.join(failed)}。修好，或在 perf/waivers.json 写明放行理由和到期日。")
if skipped:
    print(f"\n通过，但 {len(skipped)} 项没测：{', '.join(skipped)}（没有评测数据）")
else:
    print("\n全部通过")
