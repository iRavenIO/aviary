#!/usr/bin/env python3
"""Writes api.json: the run API (api/run/v1/openapi.yaml) as JSON, with the digest of the file it came from.

Go has no YAML reader in its library, and a module cannot embed a file from outside itself. A test compares
the digest with the YAML file. Needs PyYAML.

Usage, from anywhere: python3 go/run/make_api.py
"""

import hashlib
import json
import pathlib

import yaml

here = pathlib.Path(__file__).resolve().parent
source = (here.parent.parent / "api" / "run" / "v1" / "openapi.yaml").read_bytes()
out = {"source_sha384": hashlib.sha384(source).hexdigest(), "api": yaml.safe_load(source)}
(here / "api.json").write_text(json.dumps(out, indent=1, sort_keys=True, ensure_ascii=False) + "\n", encoding="utf-8")
