#!/usr/bin/env python3
"""Render a standalone CloudFormation template offline. Never calls AWS."""
from pathlib import Path
from textwrap import indent

root = Path(__file__).resolve().parent
template = (root / "aws-mac-guard.yaml.in").read_text()
source = (root / "aws_mac_guard.py").read_text()
compile(source, "index.py", "exec")
marker = "          # INSERT_GUARD"
if template.count(marker) != 1:
    raise SystemExit("Missing or duplicate Lambda insertion point")
print(template.replace(marker, indent(source.rstrip(), " " * 10)), end="")
