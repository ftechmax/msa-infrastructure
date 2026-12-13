#!/usr/bin/env python3
"""Writes a JSON schema for every CRD in the given manifests, for kubeconform.

Usage: crd_schemas.py <output-dir> <manifest>...

The schemas come from the CRDs this repository installs, so they always match the
pinned versions. Unknown fields are rejected, as the API server does on apply.
"""

import json
import pathlib
import sys

import yaml

OBJECT_FIELDS = {
    "apiVersion": {"type": "string"},
    "kind": {"type": "string"},
    "metadata": {"type": "object"},
}


def strict(schema):
    if not isinstance(schema, dict):
        return schema
    schema = dict(schema)
    if "items" in schema:
        schema["items"] = strict(schema["items"])
    if "additionalProperties" in schema:
        schema["additionalProperties"] = strict(schema["additionalProperties"])
    if "properties" in schema:
        schema["properties"] = {k: strict(v) for k, v in schema["properties"].items()}
        if not schema.get("x-kubernetes-preserve-unknown-fields"):
            schema.setdefault("additionalProperties", False)
    return schema


def main():
    out = pathlib.Path(sys.argv[1])
    count = 0
    for path in sys.argv[2:]:
        with open(path, encoding="utf-8") as manifest:
            for doc in yaml.load_all(manifest, Loader=yaml.CSafeLoader):
                if not doc or doc.get("kind") != "CustomResourceDefinition":
                    continue
                spec = doc["spec"]
                for version in spec["versions"]:
                    schema = dict(version["schema"]["openAPIV3Schema"])
                    if "properties" in schema:
                        schema["properties"] = OBJECT_FIELDS | schema["properties"]
                    name = f"{spec['names']['kind'].lower()}_{version['name']}.json"
                    target = out / spec["group"] / name
                    target.parent.mkdir(parents=True, exist_ok=True)
                    target.write_text(json.dumps(strict(schema)), encoding="utf-8")
                    count += 1
    print(f"Wrote {count} CRD schemas.")


main()
