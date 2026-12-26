"""Prints what ESI's published spec says about a few routes, in short form."""
import json
import re
import urllib.request

URL = "https://esi.evetech.net/meta/openapi.json?compatibility_date=2026-11-19"
request = urllib.request.Request(URL, headers={"User-Agent": "coalition-connection (https://github.com/gewnthar/coalition-connection)"})
spec = json.load(urllib.request.urlopen(request, timeout=60))


def resolve(node):
    for _ in range(8):
        if not (isinstance(node, dict) and "$ref" in node):
            return node
        at = spec
        for part in node["$ref"].lstrip("#/").split("/"):
            at = at[part]
        node = at
    return node


def short(node, depth=0):
    node = resolve(node)
    if not isinstance(node, dict) or depth > 5:
        return "..."
    if "enum" in node:
        return "enum" + json.dumps(node["enum"])
    if node.get("type") == "array":
        return "[" + short(node.get("items", {}), depth + 1) + "]"
    if "properties" in node:
        need = set(node.get("required", []))
        return "{" + ", ".join(k + ("" if k in need else "?") + ": " + short(v, depth + 1) for k, v in node["properties"].items()) + "}"
    if "oneOf" in node:
        return "oneOf(" + " | ".join(short(v, depth + 1) for v in node["oneOf"]) + ")"
    return str(node.get("type", "?")) + (":" + node["format"] if "format" in node else "")


wanted = re.compile(r"industry/jobs|mercenary|den[s]?\b|characters/\{character_id\}/notifications$", re.I)
for path, item in spec["paths"].items():
    if not wanted.search(path):
        continue
    for method, op in item.items():
        if not isinstance(op, dict) or "responses" not in op:
            continue
        print("==", method.upper(), path)
        print("  ", (op.get("description") or op.get("summary") or "")[:600].replace("\n", " "))
        print("   security", op.get("security"), {k: v for k, v in op.items() if k.startswith("x-")})
        print("   params", [(p.get("name"), short(p.get("schema", {}))[:120]) for p in map(resolve, op.get("parameters", [])) if p.get("in") == "query"])
        ok = resolve(op["responses"].get("200", {}))
        print("   headers", list(ok.get("headers", {})))
        for body in ok.get("content", {}).values():
            print("   200", short(body.get("schema", {}))[:9000])
print("paths with mercenary:", [p for p in spec["paths"] if "mercenar" in p.lower()])
