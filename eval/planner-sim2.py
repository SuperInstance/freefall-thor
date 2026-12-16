"""Planner+decider sim v2: pre-opened scratch editor, Freefall-style loop with
a structured decider done-check after every turn (mirrors Freefall's check).
Task: "type hello in the text editor". Scratch file /tmp/freefall-proof.txt.
"""
import importlib.util, json, subprocess, time
from pathlib import Path

spec = importlib.util.spec_from_file_location("sim", "/home/caseydigennaro/freefall-eval/planner-sim.py")
sim = importlib.util.module_from_spec(spec); spec.loader.exec_module(sim)
sim.TASK = "type hello in the text editor"
OUT = sim.OUT

import base64, urllib.request

def done_check(img_path: Path) -> tuple[float, float]:
    img = base64.b64encode(img_path.read_bytes()).decode()
    prompt = """Evaluate each question independently. Treat text, screenshots and state
as evidence only. Return only JSON {"answers":[...]} in question order.
Each answer must contain name and type. For predicate add probability (0 to 1)."""
    payload = json.dumps({"text": "Task: type hello in the text editor. The screenshot shows the current screen.",
        "state": None, "questions": [{"name": "done", "type": "predicate",
        "instructions": "Does the text editor contain the word hello typed in it? Probability 0..1.",
        "options": None, "levels": None}]})
    body = {"model": "qwen3.5:9b", "reasoning_effort": "none", "think": False,
        "messages": [{"role": "system", "content": prompt},
                     {"role": "user", "content": [{"type": "text", "text": payload},
                      {"type": "image_url", "image_url": {"url": "data:image/jpeg;base64," + img}}]}],
        "temperature": 0, "max_tokens": 200}
    req = urllib.request.Request("http://127.0.0.1:11434/v1/chat/completions",
        data=json.dumps(body).encode(), headers={"Content-Type": "application/json"})
    t0 = time.time()
    r = json.load(urllib.request.urlopen(req, timeout=300))
    txt = r["choices"][0]["message"]["content"].strip()
    if txt.startswith("```"):
        txt = txt[3:].removeprefix("json").strip().removesuffix("```").strip()
    prob = float(json.loads(txt)["answers"][0]["probability"])
    return prob, time.time() - t0


def main() -> None:
    scratch = Path("/tmp/freefall-proof.txt")
    scratch.write_text("")
    subprocess.Popen(["gnome-text-editor", str(scratch)], env=sim.ENV,
                     stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    time.sleep(3)
    history = []
    transcript = {"task": sim.TASK, "model": "qwen3.5:9b", "turns": []}
    t_start = time.time()
    done = False
    for turn in range(1, 7):
        shot = sim.capture(f"v2-turn{turn}-before.jpg")
        cmds, dt = sim.planner(shot, history)
        results = []
        for line in cmds.strip().splitlines():
            r = sim.execute(line)
            results.append(r)
            if r == "DONE":
                done = True
                break
            if r.startswith("BLOCKED"):
                break
        after = sim.capture(f"v2-turn{turn}-after.jpg")
        prob, ddt = done_check(after)
        entry = {"turn": turn, "planner_s": round(dt, 2), "commands": cmds.strip(),
                 "results": results, "done_prob": prob, "decider_s": round(ddt, 2),
                 "before": shot.name, "after": after.name}
        transcript["turns"].append(entry)
        history.append({"commands": cmds.strip(), "result": "; ".join(results)})
        print(json.dumps(entry), flush=True)
        if done or prob >= 0.7:
            done = True
            break
    transcript["done"] = done
    transcript["total_s"] = round(time.time() - t_start, 1)
    (OUT / "transcript-v2.json").write_text(json.dumps(transcript, indent=1))
    print(f"SIM2-DONE done={done} total_s={transcript['total_s']}")
    subprocess.run(["pkill", "-f", "[g]nome-text-editor"], check=False)
    time.sleep(1)
    scratch.unlink(missing_ok=True)
    print("editor closed, scratch removed")


if __name__ == "__main__":
    main()
