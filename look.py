import gzip, json, sys, urllib.request, collections
UA = "coalition-connection/0.2.0-dev (+https://github.com/gewnthar/coalition-connection)"
def get(url):
    r = urllib.request.urlopen(urllib.request.Request(url, headers={"User-Agent": UA, "Accept-Encoding": "gzip"}), timeout=120)
    b = r.read()
    return gzip.decompress(b) if b[:2] == b"\x1f\x8b" else b
idx = json.loads(get("https://sde.evetech.net/tranquility/latest/"))
T = idx["tables"]; print("release", idx["release"])
def load(name):
    raw = get(T[name]["jsonl"]["url"]); lines = [l for l in raw.split(b"\n") if l]
    print(f"\n== {name}: {len(lines)} records, {len(raw)/1e6:.1f} MB, longest line {max(map(len, lines))} bytes")
    return [json.loads(l) for l in lines]
def en(r):
    n = r.get("name"); return n if isinstance(n, str) or n is None else n.get("en")
def names(rows, key):
    miss = [r[key] for r in rows if not en(r)]
    long = [(r[key], len(en(r).encode())) for r in rows if en(r) and len(en(r).encode()) > 200]
    ctrl = [(r[key], en(r)) for r in rows if en(r) and any(ord(c) < 32 or ord(c) == 127 for c in en(r))]
    print("no English name:", len(miss), miss[:8], "| over 200 bytes:", long[:8], "| control characters:", [(a, ascii(b)) for a, b in ctrl[:8]], "| longest", max(len((en(r) or "").encode()) for r in rows))
    ids = [r.get(key) for r in rows]; print("ids", min(ids), "to", max(ids), "| repeated", len(ids) - len(set(ids)), "| zero:", [en(r) for r in rows if r[key] == 0])
def fields(rows):
    c = collections.Counter(k for r in rows for k in r); print("fields:", dict(c))
types = load("types"); names(types, "typeID"); fields(types)
print("groupID 0:", [r["typeID"] for r in types if not r.get("groupID")][:8], "| volume: missing", sum("volume" not in r for r in types), "negative", [r["typeID"] for r in types if r.get("volume", 0) < 0][:8], "max", max(r.get("volume", 0) for r in types))
print("capacity: missing", sum("capacity" not in r for r in types), "negative", [r["typeID"] for r in types if r.get("capacity", 0) < 0][:8], "| published", sum(bool(r.get("published")) for r in types), "| packagedVolume missing", sum("packagedVolume" not in r for r in types), "of published", sum("packagedVolume" not in r for r in types if r.get("published")))
print("kinds:", collections.Counter((type(r.get("published")).__name__, type(r.get("volume")).__name__, type(r.get("capacity")).__name__) for r in types).most_common(6))
groups = load("groups"); names(groups, "groupID"); fields(groups); print("categoryID 0:", [r["groupID"] for r in groups if not r.get("categoryID")][:8])
cats = load("categories"); names(cats, "categoryID"); fields(cats)
G = {r["groupID"] for r in groups}; C = {r["categoryID"] for r in cats}; TY = {r["typeID"]: r for r in types}
print("types in no group:", [r["typeID"] for r in types if r.get("groupID") not in G][:8], "| groups in no category:", [r["groupID"] for r in groups if r.get("categoryID") not in C][:8])
sysm = load("mapSolarSystems"); names(sysm, "solarSystemID"); fields(sysm)
print("security", min(r.get("securityStatus", 0) for r in sysm), "to", max(r.get("securityStatus", 0) for r in sysm), "missing", sum("securityStatus" not in r for r in sysm))
sch = load("planetSchematics"); names(sch, "schematicID"); fields(sch)
print("most types", max(len(r["types"]) for r in sch), "| cycle", sorted({r["cycleTime"] for r in sch}), "| quantities below 1:", sum(t["quantity"] < 1 for r in sch for t in r["types"]), "| types not there:", sum(t["typeID"] not in TY for r in sch for t in r["types"]))
bp = load("blueprints"); fields(bp)
acts = collections.Counter(a for b in bp for a in b["activities"]); print("activities:", dict(acts))
print("keys in an activity:", dict(collections.Counter(k for b in bp for a in b["activities"].values() for k in a)))
for part in ("materials", "products", "skills"):
    print(part, "most", max(len(a.get(part, [])) for b in bp for a in b["activities"].values()), "keys", dict(collections.Counter(k for b in bp for a in b["activities"].values() for m in a.get(part, []) for k in m)))
print("largest material amount", max(m["quantity"] for b in bp for a in b["activities"].values() for m in a.get("materials", [])), "| largest time", max(a.get("time", 0) for b in bp for a in b["activities"].values()), "| limits", min(b.get("maxProductionLimit", 0) for b in bp), "to", max(b.get("maxProductionLimit", 0) for b in bp))
print("blueprints not a type:", [b["blueprintTypeID"] for b in bp if b["blueprintTypeID"] not in TY][:8], "| not published:", sum(not TY.get(b["blueprintTypeID"], {}).get("published") for b in bp))
print("materials not a type:", len({m["typeID"] for b in bp for a in b["activities"].values() for m in a.get("materials", []) if m["typeID"] not in TY}))
# What makes each type: published blueprints and reactions, and schematics.
makes = collections.defaultdict(list)
for b in bp:
    if not TY.get(b["blueprintTypeID"], {}).get("published"): continue
    for act in ("manufacturing", "reaction"):
        a = b["activities"].get(act)
        for p in (a or {}).get("products", []):
            makes[p["typeID"]].append((act, b["blueprintTypeID"], [m["typeID"] for m in a.get("materials", [])]))
for r in sch:
    for o in [t for t in r["types"] if not t["isInput"]]:
        makes[o["typeID"]].append(("planet", r["schematicID"], [t["typeID"] for t in r["types"] if t["isInput"]]))
multi = {t: v for t, v in makes.items() if len(v) > 1}
print("\nthings that can be made:", len(makes), "| made in more than one way:", len(multi), [(en(TY[t]), [(x[0], x[1]) for x in v]) for t, v in list(multi.items())[:6]])
memo = {}
def chain(t, seen=()):
    if t in seen: return ("cycle", {t})
    if t in memo: return memo[t]
    if t not in makes: return (0, {t})
    depth, items = 0, {t}
    for m in makes[t][0][2]:
        d, i = chain(m, seen + (t,))
        if d == "cycle": print("cycle through", en(TY[m])); return ("cycle", {t})
        depth = max(depth, d + 1); items |= i
    memo[t] = (depth, items); return memo[t]
res = sorted(((chain(t), t) for t in makes), key=lambda x: (x[0][0] if x[0][0] != "cycle" else 99, len(x[0][1])), reverse=True)
print("deepest chains (steps, different items):", [(en(TY[t]), d, len(i)) for (d, i), t in res[:8]])
print("widest chains:", [(en(TY[t]), d, len(i)) for (d, i), t in sorted(res, key=lambda x: len(x[0][1]), reverse=True)[:8]])
for want in ("Rifter", "Wolf", "Raven", "Archon", "Avatar", "Keepstar", "Robotics", "Fullerides"):
    for t in [k for k in makes if en(TY.get(k, {})) == want]: print(want, "steps", chain(t)[0], "different items", len(chain(t)[1]))
