#!/usr/bin/env python3
"""Writes the k3s settings from dev/cloud-init/user-data.yaml to /etc/rancher/k3s.

Usage: k3s_config.py <node-ip>

Keeps the k3s cluster in CI configured like the local VM. Needs root.
"""

import pathlib
import re
import sys

import yaml

TEMPLATE = pathlib.Path(__file__).parents[2] / "dev/cloud-init/user-data.yaml"
FILES = ["/etc/rancher/k3s/config.yaml", "/etc/rancher/k3s/registries.yaml"]


def main():
    values = {"VM_IP": sys.argv[1], "HOSTNAME": "msa-k3s", "DOMAIN": "kube.internal"}
    user_data = yaml.safe_load(TEMPLATE.read_text(encoding="utf-8"))
    contents = {f["path"]: f["content"] for f in user_data["write_files"]}
    for path in FILES:
        text = re.sub(r"\{\{([A-Z0-9_]+)\}\}", lambda m: values[m[1]], contents[path])
        target = pathlib.Path(path)
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(text, encoding="utf-8")
        print(f"# {path}\n{text}")


main()
