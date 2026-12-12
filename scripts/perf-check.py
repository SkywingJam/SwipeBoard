"""性能检测：输入逻辑、解码结果对比和 perf/thresholds.json 中的指标。

用法：python3 scripts/perf-check.py [--record]
- 不带参数：检测并打印，超标且没有有效放行记录时退出码为 1。
- --record：把这次结果追加到 perf/history.jsonl（提交新功能前用，和功能一起提交）。

真实数据准确率（阈值里标了 "requires": "eval_data" 的指标）用仓库外的评测数据文件夹：
$SWIPEBOARD_EVAL_DIR，没设时 ~/Working Bench/SwipeBoard-data（见 docs/development.md“评测数据”）。
默认目录不存在时标成“未测”，并跳过真轨迹解码对比。指定目录或默认目录存在时，先校验四份固定评测集。
旧版解码对比约需几分钟。

放行（perf/waivers.json）：超标但有正当理由时，加一条
  {"metric": "指标名", "allow": 放宽到的值, "reason": "理由", "expires": "YYYY-MM-DD"}
理由为空、到期日不是合法日期或已过期、或实测值超过 allow，都不算放行。
"""
import datetime
import json
import os
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
os.chdir(ROOT)


def run(cmd, *, env=None):
    r = subprocess.run(cmd, capture_output=True, text=True, env=env)
    if r.returncode != 0:
        print(r.stdout[-3000:], r.stderr[-3000:])
        sys.exit(f"命令失败：{' '.join(cmd)}")
    return r.stdout


print("编译……")
run(["swift", "build", "-c", "release", "-j", "4"])

eval_dir = os.environ.get("SWIPEBOARD_EVAL_DIR", os.path.expanduser("~/Working Bench/SwipeBoard-data"))
have_data = "SWIPEBOARD_EVAL_DIR" in os.environ or os.path.lexists(eval_dir)
if have_data:
    print("固定评测集校验……", flush=True)
    check = subprocess.run([".build/release/swipecheck", "--check-replay-data", eval_dir])
    if check.returncode != 0:
        sys.exit("固定评测集校验失败")

print("输入逻辑检查……")
out = run([".build/release/swipecheck"])
# App 这一层的无界面检查（滑动删词、移动键盘时收起等，见 Sources/SwipeBoard/AppLogicChecks.swift），一起计数。
out += run([".build/release/SwipeBoard", "--check-logic"])
fails = [l for l in out.splitlines() if "FAIL" in l]
oks = sum(1 for l in out.splitlines() if l.startswith("  ok"))
if fails:
    print("\n".join(fails))
    sys.exit(f"输入逻辑检查有 {len(fails)} 项失败")
if oks == 0:
    sys.exit("输入逻辑检查没有执行任何一项（输出格式变了？）")
print(f"  {oks} 项全部通过")

metrics = {"logic_checks": oks}
with tempfile.TemporaryDirectory() as tmp:
    print("识别性能和准确率……")
    run([".build/release/swipecheck", "--perf", "--json", f"{tmp}/perf.json"])
    metrics.update(json.load(open(f"{tmp}/perf.json")))
    print("重画耗时……")
    run([".build/release/SwipeBoard", "--bench-draw", f"{tmp}/draw.json"])
    metrics.update(json.load(open(f"{tmp}/draw.json")))
    user_test = os.path.join(eval_dir, "user", "test")
    futo_test = os.path.join(eval_dir, "futo", "futo-test-3000.jsonl")
    if have_data:
        print(f"真实数据准确率（{eval_dir}）……")
        run([".build/release/swipecheck", "--replay", user_test, "--json", f"{tmp}/user.json"])
        u = json.load(open(f"{tmp}/user.json"))
        metrics["real_en_top1_pct"] = u.get("en_top1_pct")
        metrics["real_zh_top1_pct"] = u.get("zh_top1_pct")
        run([".build/release/swipecheck", "--replay", "--context", futo_test, "--json", f"{tmp}/futo.json"])
        metrics["futo_top1_pct"] = json.load(open(f"{tmp}/futo.json")).get("en_top1_pct")
        # 旧版解码对比只在关掉相近轨迹几项时做（冻结的参考实现没有它们），默认参数的效果另由这项把关。
        futo_dev = os.path.join(eval_dir, "futo", "futo-dev-1000.jsonl")
        run([".build/release/swipecheck", "--replay", "--context", futo_dev, "--json", f"{tmp}/futo-dev.json"])
        metrics["futo_dev_top1_pct"] = json.load(open(f"{tmp}/futo-dev.json")).get("en_top1_pct")
    else:
        print(f"真实数据准确率：找不到评测数据（{eval_dir}），跳过")

    print("与旧版解码器逐笔对比……", flush=True)
    replay_paths = [os.path.join(eval_dir, name) for name in
                    ("user/train", "user/test", "futo/futo-dev-1000.jsonl", "futo/futo-test-3000.jsonl")]
    env = dict(os.environ, SWIPEBOARD_LEXICON=f"{tmp}/decoder-words.json")
    print(run([".build/release/swipecheck", "--decoder-equivalence",
               *(replay_paths if have_data else [])], env=env).rstrip())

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
