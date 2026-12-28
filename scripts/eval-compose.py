#!/usr/bin/env python3
"""Runs the cases of evals/compose against a provider: see docs/compose.md. `make eval-compose PROVIDER=claude` starts it.

build/compose-eval knows the cases, the providers and the checks. This starts the programs and posts to the services it
names, a few at once, and writes the table. The answers stay in build/eval-compose/.
"""
import argparse
import datetime
import json
import os
import re
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
from concurrent.futures import ThreadPoolExecutor

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
EVAL = os.path.join(ROOT, "build", "compose-eval")
CASES = os.path.join(ROOT, "evals", "compose")
TABLES = os.path.join(ROOT, "docs", "compose-evals.md")
ASK_SECONDS = 240  # as in the app
SONG_REQUESTS = 40  # as in the app, unless its settings say otherwise


def ask_eval(*args):
    done = subprocess.run([EVAL, *args], capture_output=True, text=True)
    if done.returncode != 0:
        sys.exit(done.stderr.strip() or f"{EVAL} {args[0]}: status {done.returncode}")
    return done.stdout


def tokens_of(text):
    """What an answer says it took. Claude Code writes one object, Codex a line for each, and services one."""
    took_in = took_out = 0
    for part in [text] if text.lstrip().startswith("{") and "\n{" not in text.strip() else text.splitlines():
        try:
            usage = json.loads(part).get("usage") or {}
        except (ValueError, AttributeError):
            continue
        # OpenAI counts what came from its cache among the input already, Anthropic beside it.
        for name in ("input_tokens", "prompt_tokens", "cache_read_input_tokens", "cache_creation_input_tokens"):
            took_in += usage.get(name) or 0
        took_out += usage.get("output_tokens") or usage.get("completion_tokens") or 0
    return took_in, took_out


def carry_out(step):
    began = time.monotonic()
    ok, out, errors = False, "", ""
    if step["do"] == "run":
        env = {k: v for k, v in os.environ.items() if k not in step["unset"]}
        env.update(e.split("=", 1) for e in step["env"])
        # An empty folder, as in the app, so that a program finds nothing to read.
        with tempfile.TemporaryDirectory() as empty:
            try:
                done = subprocess.run([step["program"], *step["args"]], input=step["input"], env=env, cwd=empty, capture_output=True, text=True, timeout=ASK_SECONDS)
                ok, out, errors = done.returncode == 0, done.stdout, done.stderr
            except subprocess.TimeoutExpired:
                errors = f"It did not answer within {ASK_SECONDS} seconds."
            except OSError as e:
                errors = f"It cannot be started: {e.strerror}."
    else:
        key = os.environ.get("COMPOSE_KEY", "")
        headers = dict(h.replace("{key}", key).split(": ", 1) for h in step["headers"])
        try:
            with urllib.request.urlopen(urllib.request.Request(step["url"], step["input"].encode(), headers), timeout=ASK_SECONDS) as reply:
                ok, out = True, reply.read().decode()
        except urllib.error.HTTPError as e:
            out = e.read().decode(errors="replace")
        except (OSError, ValueError) as e:
            errors = str(e)
        if key:
            out, errors = out.replace(key, "{key}"), errors.replace(key, "{key}")
    took_in, took_out = tokens_of(out)
    return {"ok": ok, "out": out, "errors": errors[-2000:], "seconds": time.monotonic() - began, "tokens_in": took_in, "tokens_out": took_out}


def go(case, number, a, runs):
    """One run of a case. What is there from before goes on where it was cut off."""
    path = os.path.join(runs, f"{case}.{number}.json")
    run = {"tries": []}
    if os.path.exists(path):
        with open(path) as f:
            run = json.load(f)

    def keep():
        with open(path + ".new", "w") as f:
            json.dump(run, f)
        os.replace(path + ".new", path)

    if not run["tries"]:
        keep()
    while True:
        step = json.loads(ask_eval("next", CASES, case, a.provider, a.model, a.url, path))
        if step["do"] == "done":
            break
        run["tries"].append(carry_out(step))
        keep()
    if a.judge and not run.get("judged"):
        step = json.loads(ask_eval("judged", CASES, case, a.provider, a.model, a.url, path))
        if step["do"] != "done":
            run["judged"] = carry_out(step)
            keep()
    print(f"  {case} {number}: {sum(t['seconds'] for t in run['tries']):.0f} s", file=sys.stderr, flush=True)


def write_song(said, a, runs):
    """A whole song from one request: the outline, and a request for each step. An answer is kept as soon as it is there."""
    path = os.path.join(runs, "song.json")
    song = {"said": said, "tries": []}
    if a.go_on and os.path.exists(path):
        with open(path) as f:
            song = json.load(f)
    while True:
        with open(path, "w") as f:
            json.dump(song, f)
        step = json.loads(ask_eval("song", a.provider, a.model, a.url, path))
        if step["do"] == "done":
            break
        if len(song["tries"]) >= SONG_REQUESTS:
            print(f"It stops after {SONG_REQUESTS} requests.", file=sys.stderr)
            break
        song["tries"].append(carry_out(step))
        print(f"  request {len(song['tries'])}: {song['tries'][-1]['seconds']:.0f} s", file=sys.stderr, flush=True)
    print(ask_eval("sung", a.provider, a.model, a.url, path))


def write_table(name, about, table):
    """Puts the table in the place of the last one of the same provider."""
    with open(TABLES) as f:
        text = f.read()
    part = f"<!-- {name} -->\n## {name}\n\n{about}\n\n{table.strip()}\n<!-- end {name} -->"
    was = re.compile(rf"<!-- {re.escape(name)} -->.*?<!-- end {re.escape(name)} -->", re.S)
    text = was.sub(lambda _: part, text) if was.search(text) else f"{text.rstrip()}\n\n{part}\n"
    with open(TABLES, "w") as f:
        f.write(text)


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("provider", help="the beginning of a provider's id, such as claude, or a .json file of your own")
    p.add_argument("--model", default="")
    p.add_argument("--url", default="", help="for the provider \"custom\"; its key, if it needs one, is in COMPOSE_KEY")
    p.add_argument("--runs", type=int, default=3)
    p.add_argument("--jobs", type=int, default=6)
    p.add_argument("--cases", default="", help="only the cases whose name has one of these in it, with commas between")
    p.add_argument("--judge", action="store_true", help="have the model judge what no program can check")
    p.add_argument("--name", default="", help="another folder in build/eval-compose for the answers, to compare two")
    p.add_argument("--go-on", action="store_true", help="keep the answers there are, and ask only for what is missing")
    p.add_argument("--keep", action="store_true", help="keep good answers as the recorded ones")
    p.add_argument("--song", default="", help="write a whole song from these words instead, and say what came of it")
    a = p.parse_args()
    name = " ".join(filter(None, [os.path.basename(a.provider).removesuffix(".json"), a.model]))
    runs = os.path.join(ROOT, "build", "eval-compose", a.name or re.sub(r"[^\w.-]+", "-", name))
    os.makedirs(runs, exist_ok=True)
    if a.song:
        write_song(a.song, a, runs)
        return
    cases = [c for c in ask_eval("list", CASES).split() if not a.cases or any(part in c for part in a.cases.split(","))]
    if not cases:
        sys.exit("No case has that in its name.")
    if not a.go_on:
        for f in os.listdir(runs):
            if f.rsplit(".", 2)[0] in cases:
                os.remove(os.path.join(runs, f))
    if not "offline".startswith(a.provider):
        # One round after the other, so that a run that is stopped has asked for every case.
        with ThreadPoolExecutor(a.jobs) as pool:
            for done in [pool.submit(go, c, n, a, runs) for n in range(1, a.runs + 1) for c in cases]:
                done.result()
    table = ask_eval("table", CASES, a.provider, runs)
    print(table)
    if a.keep:
        ask_eval("keep", CASES, a.provider, runs, a.model)
    # A part of the cases, or answers under another name, are a trial and not the last run.
    if not a.cases and not a.name:
        commit = subprocess.run(["git", "rev-parse", "--short", "HEAD"], cwd=ROOT, capture_output=True, text=True).stdout.strip()
        write_table(name, f"{datetime.date.today()}, on {commit}: {len(cases)} cases, {a.runs if a.provider != 'offline' else 1} times each.", table)


if __name__ == "__main__":
    main()
