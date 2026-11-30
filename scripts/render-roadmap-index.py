#!/usr/bin/env python3
"""Render/check the selected release workstream index from issues.json."""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

from release.release_line import roadmap_dir


ROOT = Path(__file__).resolve().parents[1]


def render(manifest: Path) -> str:
    document = json.loads(manifest.read_text(encoding="utf-8"))
    if document["schemaVersion"] == 3:
        return render_work_plan(document)
    issues = document["issues"]
    master = next(issue for issue in issues if issue["kind"] == "master")
    epics = sorted((issue for issue in issues if issue["kind"] == "epic"), key=lambda issue: issue["phase"])
    lines = [
        f"# {document['release']} Workstream Index",
        "",
        "> Generated deterministically from `issues.json` by `scripts/render-roadmap-index.py`. Edit GitHub/`issues.json`, then regenerate; do not hand-edit this file.",
        "",
        f"Master: [#{master['number']}]({master['url']}) — {master['title']}",
        "",
        f"Ledger: {document['counts']['epics']} phase epics, {document['counts']['workstreams']} child workstreams, {document['counts']['total']} total roadmap issues.",
        "",
    ]
    for epic in epics:
        phase = epic["phase"]
        lines.extend([
            f"## {epic['title']}",
            "",
            f"Epic: [#{epic['number']}]({epic['url']}) — {epic['releaseDisposition']}",
            "",
            "| Marker | Issue | Workstream | Release disposition | Recorded state |",
            "| --- | ---: | --- | --- | --- |",
        ])
        children = sorted(
            (issue for issue in issues if issue["kind"] == "workstream" and issue["phase"] == phase),
            key=lambda issue: issue["child"],
        )
        for child in children:
            title = child["title"].split(": ", 1)[-1].replace("|", "\\|")
            state = "open" if child["state"] == "open" else "closed: " + child["stateReason"].replace("_", " ")
            lines.append(f"| `{child['marker']}` | [#{child['number']}]({child['url']}) | {title} | {child['releaseDisposition']} | {state} |")
        lines.append("")
    return "\n".join(lines).rstrip() + "\n"


def render_work_plan(document: dict) -> str:
    lines = [
        f"# {document['release']} Workstream Index",
        "",
        "Generated from `issues.json`. See the [work plan](IMPLEMENTATION_PLAN.md#6-work-plan) for dependencies and acceptance criteria.",
        "",
    ]
    for phase in document["phases"]:
        lines.extend([
            f"## Phase {phase['number']} — {phase['title']}",
            "",
            "| Work item | Issue | Title |",
            "| --- | ---: | --- |",
        ])
        for issue in document["issues"]:
            if issue["phase"] == phase["number"]:
                title = issue["title"].replace("|", "\\|")
                number = issue["number"]
                url = f"https://github.com/{document['repository']}/issues/{number}"
                lines.append(f"| `{issue['marker']}` | [#{number}]({url}) | {title} |")
        lines.append("")
    return "\n".join(lines).rstrip() + "\n"


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("command", choices=["write", "check"])
    parser.add_argument("--manifest", type=Path)
    arguments = parser.parse_args()
    manifest = arguments.manifest or roadmap_dir(ROOT) / "issues.json"
    output = manifest.with_name("WORKSTREAM_INDEX.md")
    expected = render(manifest)
    if arguments.command == "write":
        output.write_text(expected, encoding="utf-8")
        print(f"roadmap index: wrote {output}")
        return 0
    actual = output.read_text(encoding="utf-8") if output.exists() else ""
    if actual != expected:
        print("roadmap index is stale; run scripts/render-roadmap-index.py write", file=sys.stderr)
        return 1
    print("roadmap index: generated workstream document agrees with issues.json")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
