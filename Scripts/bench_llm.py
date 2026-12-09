"""Benchmark a running llama-server: prompt processing and generation speed at a short and a long prompt.

Usage: python Scripts/bench_llm.py [--url http://127.0.0.1:8081] [--long 18700] [--gen 200] [--runs 2]

Talks to llama-server's native /completion endpoint (not the wake proxy) and reads its own `timings`, so the
numbers are the server's, not network overhead. The long prompt is generated filler text of about --long tokens;
each run changes its first line so the prompt cache cannot serve it. Prints one line per run and a median.
"""
import argparse
import json
import statistics
import time
import urllib.request


def post(url, body, timeout=1800):
    req = urllib.request.Request(url, data=json.dumps(body).encode(), headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.load(r)


def count_tokens(base, text):
    return len(post(base + "/tokenize", {"content": text})["tokens"])


def filler(base, target, tag):
    para = ("The committee reviewed the quarterly logistics report, noting delays at two regional depots, "
            "a rise in fuel costs, and a proposal to consolidate night shipments. ")
    text = f"Run {tag}. Read the notes below, then answer the question at the end.\n\n"
    per = max(1, count_tokens(base, para))
    text += para * max(1, target // per)
    return text + "\n\nQuestion: in two sentences, what problems did the committee note?"


def run(base, prompt, gen):
    t0 = time.time()
    r = post(base + "/completion", {"prompt": prompt, "n_predict": gen, "temperature": 0.7, "cache_prompt": False})
    t = r.get("timings", {})
    return {
        "prompt_n": t.get("prompt_n"), "pp": t.get("prompt_per_second"),
        "gen_n": t.get("predicted_n"), "tg": t.get("predicted_per_second"), "wall": time.time() - t0,
    }


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--url", default="http://127.0.0.1:8081")
    ap.add_argument("--long", type=int, default=18700, help="approximate tokens in the long prompt")
    ap.add_argument("--gen", type=int, default=200)
    ap.add_argument("--runs", type=int, default=2)
    a = ap.parse_args()
    base = a.url.rstrip("/")
    for label, make in (("short", lambda i: f"Run {i}. Write a short paragraph about autumn in a mountain town."),
                        ("long", lambda i: filler(base, a.long, i))):
        rows = []
        for i in range(a.runs):
            r = run(base, make(f"{label}-{i}-{time.time_ns()}"), a.gen)
            rows.append(r)
            print(f"{label:5} run {i + 1}: prompt {r['prompt_n']} tok @ {r['pp']:.1f} tok/s | "
                  f"gen {r['gen_n']} tok @ {r['tg']:.2f} tok/s | {r['wall']:.1f} s")
        print(f"{label:5} median: prompt {statistics.median(r['pp'] for r in rows):.1f} tok/s, "
              f"gen {statistics.median(r['tg'] for r in rows):.2f} tok/s")


if __name__ == "__main__":
    main()
