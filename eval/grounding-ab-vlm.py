# A/B grounding for Qwen3-VL-30B-A3B on llama-server :8002 (same targets/method as grounding-eval2.py)
import base64, json, re, time, urllib.request
img = base64.b64encode(open("/home/caseydigennaro/freefall-eval/desktop-1280.jpg","rb").read()).decode()
TARGETS = [
 ("Firefox icon in the left dock", (14,354)),
 ("Terminal icon on the right side of the desktop", (965,493)),
 ("Trash icon near the bottom of the left dock", (14,597)),
 ("the close X button of the notification at the top", (634,53)),
 ("L4T-README folder icon on the right side of the desktop", (965,611)),
 ("the show-applications grid icon at the bottom-left corner", (14,958)),
]
def ask(prompt):
    body = {"model":"qwen3-vl-30b-a3b","messages":[{"role":"user","content":[
        {"type":"text","text":prompt},
        {"type":"image_url","image_url":{"url":"data:image/jpeg;base64,"+img}}]}],
        "temperature":0, "max_tokens":60}
    req = urllib.request.Request("http://127.0.0.1:8002/v1/chat/completions",
        data=json.dumps(body).encode(), headers={"Content-Type":"application/json"})
    t0=time.time(); r=json.load(urllib.request.urlopen(req, timeout=300)); dt=time.time()-t0
    return r["choices"][0]["message"]["content"], dt
results=[]
for name, truth in TARGETS:
    prompt = ("You are a computer-use agent. Coordinates are on a 0-1000 grid over the attached screenshot: 0 0 is top-left, 1000 1000 bottom-right. "
              f"Reply with exactly one line: click X Y  -- the center of: {name}. No other text.")
    txt, dt = ask(prompt)
    m = re.search(r"click\s+(\d+)\s+(\d+)", txt)
    pred = (int(m.group(1)), int(m.group(2))) if m else None
    err = round(((pred[0]-truth[0])**2+(pred[1]-truth[1])**2)**0.5,1) if pred else None
    hit = err is not None and err <= 40
    results.append({"target":name,"truth":truth,"pred":pred,"err":err,"hit":hit,"latency_s":round(dt,2),"raw":txt.strip()[:160]})
    print(json.dumps(results[-1]), flush=True)
json.dump(results, open("/home/caseydigennaro/freefall-eval/grounding-qwen3vl-30b.json","w"), indent=1)
print(f"HITS {sum(r['hit'] for r in results)}/{len(results)}")
