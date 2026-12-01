#!/usr/bin/env python3
"""Check that branch preparation cannot enter final runtime publication."""
import ast
import itertools
from pathlib import Path
import re
import unittest


class RuntimeIngredientGateTests(unittest.TestCase):
    def test_final_assembly_preflights_checkout_and_binds_attested_loader(self):
        workflow = (Path(__file__).resolve().parents[2] / ".github/workflows/runtime-ingredients.yml").read_text()
        final = workflow.split("\n  runtime-provenance:\n", 1)[1]
        inventory = final.index('validate-third-party-notices.py --root "$GITHUB_WORKSPACE" --require-qualified')
        self.assertLess(final.index('test "$(git rev-parse HEAD)" = "$GITHUB_SHA"'), inventory)
        self.assertLess(inventory, final.index("Download the successful native producer fragment"))
        self.assertLess(final.index('for subject in loader-build-inputs.tar.gz hostwright-netfilter-first'), final.index(
            'cmp "$RUNNER_TEMP/runtime-loader/hostwright-netfilter-first"'))
        self.assertLess(final.index('cmp "$RUNNER_TEMP/runtime-loader/hostwright-netfilter-first"'),
                        final.index("Prepare and verify the combined runtime source closure"))

    def test_upload_retains_all_checksummed_evidence_without_build_caches(self):
        workflow = (Path(__file__).resolve().parents[2] / ".github/workflows/runtime-ingredients.yml").read_text()
        step = workflow.split("      - name: Retain rebuilt ingredients for the reviewed pin update\n")[1].split("      - name:")[0]
        paths = re.search(r"          path: \|\n((?:            .*\n)+)", step).group(1)
        prefix = "${{ runner.temp }}/runtime-build-ingredients/"
        paths = {line.strip().removeprefix(prefix).rstrip("/") for line in paths.splitlines()}
        self.assertEqual(paths, {"checksums.sha256", "payloads", "evidence", "runtime-native-fragment"})
        self.assertIn("find payloads evidence runtime-native-fragment -type f -print0", workflow)
        self.assertIn("include-hidden-files: true", step)

    def test_event_and_source_boundaries(self):
        workflow = (Path(__file__).resolve().parents[2] / ".github/workflows/runtime-ingredients.yml").read_text()
        jobs = {name: body for name, body in re.findall(r"^  ([\w-]+):\n(.*?)(?=^  [\w-]+:|\Z)", workflow, re.M | re.S)}
        for main, official, event, ingredients, sdk_available, native_requested, native_passed in itertools.product(
                (False, True), (False, True), ("push", "pull_request", "workflow_dispatch"),
                (False, True), (False, True), (False, True), (False, True)):
            values = {"github.ref": "refs/heads/main" if main else "refs/heads/fix/pin-update",
                      "github.repository": "hostwright/hostwright" if official else "example/fork",
                      "github.event_name": event, "inputs.ingredients_only": ingredients,
                      "inputs.sdk_checkpoint_run": "1234" if sdk_available else "",
                      "inputs.native_checkpoint_run": "5678" if native_requested else "",
                      "inputs.native_checkpoint_attempt": "1" if native_requested else "",
                      "needs.source-built-swift-sdk.result": "skipped",
                      "needs.swift-sdk-evidence.result": "success",
                      "needs.runtime-build-ingredients.result": "skipped" if native_requested else "success",
                      "needs.native-checkpoint.result": "success" if native_passed else "failure",
                      "needs.guest-loader.result": "success"}
            expected = {
                "source-built-swift-sdk": main and event == "workflow_dispatch" and not sdk_available and not native_requested,
                "swift-sdk-evidence": event == "workflow_dispatch" and sdk_available and (main or (official and ingredients)) and not native_requested,
                "runtime-build-ingredients": event == "workflow_dispatch" and (main or (official and ingredients)) and not native_requested,
                "native-checkpoint": main and event == "workflow_dispatch" and native_requested,
                "guest-loader": main or (official and event == "workflow_dispatch" and ingredients),
                "runtime-provenance": main and event == "workflow_dispatch" and not ingredients and (not native_requested or native_passed),
            }
            for job, allowed in expected.items():
                expression = re.search(r"^    if: \$\{\{ (.*?) \}\}$", jobs[job], re.M).group(1)
                for key in sorted(values, key=len, reverse=True):
                    expression = expression.replace(key, repr(values[key]))
                expression = expression.replace("always()", "True").replace("&&", " and ").replace("||", " or ")
                expression = re.sub(r"\btrue\b", "True", expression)
                expression = re.sub(r"\bfalse\b", "False", expression)
                tree = ast.parse(expression, mode="eval")
                self.assertTrue(all(isinstance(node, (ast.Expression, ast.BoolOp, ast.And, ast.Or,
                                                       ast.Compare, ast.Eq, ast.NotEq, ast.Constant))
                                    for node in ast.walk(tree)))
                with self.subTest(job=job, main=main, official=official, event=event,
                                  ingredients=ingredients, sdk_available=sdk_available,
                                  native_requested=native_requested, native_passed=native_passed):
                    self.assertEqual(eval(compile(tree, "<ingredient-gate>", "eval"), {"__builtins__": {}}), allowed)


if __name__ == "__main__":
    unittest.main()
