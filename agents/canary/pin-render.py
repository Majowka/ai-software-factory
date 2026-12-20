#!/usr/bin/env python3
"""Reads the multi-document YAML of `kubectl kustomize apps/ai-factory/manifests` (the candidate render of a gitops pin) and writes a JSON bundle
for the probe Jobs of CronJob factory-pin-gate: the ConfigMaps of the `config` volume of pipeline pr-review-agent (the list the real step mounts, with
the hash suffixes of this render) renamed to pin-gate-<id>-<name>, the images (agent image for plan/implement/fix/ci-fix, reviewer image for the review),
and the ref of the factory base. Usage: pin-render.py <render.yaml> <id> > bundle.json. Exit 1 when a part is missing (a candidate that cannot render is red)."""
import json, re, sys
import yaml

path, ident = sys.argv[1], sys.argv[2]
docs = [d for d in yaml.safe_load_all(open(path)) if isinstance(d, dict)]
cms = {d["metadata"]["name"]: d for d in docs if d.get("kind") == "ConfigMap"}
review = next((d for d in docs if d.get("kind") == "Pipeline" and d["metadata"]["name"] == "pr-review-agent"), None)
if review is None:
    sys.exit("pin-render: no Pipeline pr-review-agent in the render")

def walk(o):
    if isinstance(o, dict):
        yield o
        for v in o.values():
            yield from walk(v)
    elif isinstance(o, list):
        for v in o:
            yield from walk(v)

# the `config` volume of the review step: projected sources in the order of the pipeline
sources = []
for o in walk(review):
    if o.get("name") == "config" and isinstance(o.get("projected"), dict):
        sources = [s["configMap"]["name"] for s in o["projected"].get("sources", []) if "configMap" in s]
        break
if not sources:
    sys.exit("pin-render: pr-review-agent has no projected config volume")
missing = [n for n in sources if n not in cms]
# an optional/remote ConfigMap that the render does not contain is not a bundle error only when the pipeline marks it optional; none is, so it is
if missing:
    sys.exit("pin-render: ConfigMaps of the config volume missing in the render: " + ", ".join(missing))

review_image = ""
for o in walk(review):
    if o.get("name") == "review" and "image" in o and "script" in o:
        review_image = o["image"]
        break
images = set()
for d in docs:
    for o in walk(d):
        im = o.get("image")
        if isinstance(im, str) and re.match(r"^ghcr\.io/majowka/factory-agent[:@]", im):
            images.add(im)
agent_image = next((i for i in sorted(images) if i != review_image), "")
if not agent_image or not review_image:
    sys.exit("pin-render: no agent image or reviewer image in the render")

out_cms = []
for n in sources:
    c = cms[n]
    out_cms.append({"apiVersion": "v1", "kind": "ConfigMap",
                    "metadata": {"name": f"pin-gate-{ident}-{n}", "namespace": "ai-factory", "labels": {"ai-factory/pin-gate": ident}},
                    "data": c.get("data", {}), **({"binaryData": c["binaryData"]} if c.get("binaryData") else {})})
json.dump({"id": ident, "sources": [f"pin-gate-{ident}-{n}" for n in sources], "configmaps": out_cms,
           "agent_image": agent_image, "review_image": review_image}, sys.stdout)
