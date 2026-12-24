#!/usr/bin/env python3
"""Regenerate runtime license artifacts from locally verified build evidence."""

import argparse
import copy
import hashlib
import importlib.util
import io
import json
import os
from pathlib import Path
import subprocess
import tarfile
import tempfile


HERE = Path(__file__).resolve().parent


def load(name, filename):
    spec = importlib.util.spec_from_file_location(name, HERE / filename)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


V = load("runtime_inventory_verifier", "verify-runtime-provenance.py")
NOTICES = load("runtime_inventory_notice_validator", "validate-third-party-notices.py")
ASSETS = ("kata-linux-kernel", "apple-vminit-oci", "hostwright-netfilter-loader")
RUNTIME_INVENTORY = "runtime-license-inventory.json"
THIRD_PARTY_INVENTORY = "third-party-license-inventory.json"
NOTICES_FILE = "THIRD_PARTY_NOTICES"
CONFIG_PATH = "ThirdPartyLicenses/runtime-build-recipes/kernel-actual-config-6.18.55-186"
CONFIG_DOC_PATH = "runtime-build-recipe/kernel-actual-config-6.18.55-186"
SOURCE_DOCUMENTS = "ThirdPartyLicenses/runtime-build-recipes/source-documents.json"
SOURCE_CONFIG_PATH = "kernel-actual-config-6.18.55-186"
PREVIOUS_CONFIG_DOC_PATH = "runtime-build-recipe/kernel-actual-config-6.18.15-186"
PREVIOUS_SOURCE_CONFIG_PATH = "kernel-actual-config-6.18.15-186"
KERNEL_RECIPE_PATH = "scripts/release/qualify-kernel-candidate.py"


def regular(root, relative):
    candidate = Path(root)
    for part in V.path(relative).split("/"):
        candidate /= part
        V.require(not candidate.is_symlink(), "symlink in runtime inventory input: " + relative)
    V.require(candidate.is_file() and candidate.resolve().is_relative_to(Path(root).resolve()),
              "missing regular runtime inventory input: " + relative)
    return candidate


def read_json(root, relative):
    return V.parse(regular(root, relative).read_bytes())


def sha(data):
    return hashlib.sha256(data).hexdigest()


def verify_prepared_evidence(prepared_root):
    """Run the full provenance verifier with auth disabled for local review input."""
    manifest_data = regular(prepared_root, "runtime-provenance/manifest.json").read_bytes()
    manifest = V.parse(manifest_data)
    runtime = read_json(prepared_root, "licenses/runtime-license-inventory.json")

    def fetch(name):
        return regular(prepared_root, name).read_bytes()

    payloads = {
        V.path(record["path"]): fetch("runtime-provenance/payloads/" + V.path(record["path"]))
        for record in manifest["payloads"]
    }
    result = V.verify(manifest_data, runtime, payloads, fetch, manifest["sourceCommit"],
                      require_authentication=False)
    return manifest, runtime, manifest_data, payloads, fetch, result


def source_project_data(project, fetch, project_commits=None):
    verified = V.source_project(project, fetch, project_commits)
    record = project["archive"]
    archive_data = V.bound(record, fetch)
    inventory = V.parse(V.bound(project["inventory"], fetch), limit=V.MAX_SOURCE_INVENTORY)
    with tarfile.open(fileobj=io.BytesIO(archive_data), mode="r:*") as archive:
        members = {V.path(member.name): member for member in archive.getmembers() if member.isfile()}
        V.require(len(members) == sum(member.isfile() for member in archive.getmembers()),
                  "duplicate captured source archive entry")
        result = {}
        for leaf in inventory:
            name = V.path(leaf["path"])
            V.require(name in members, "captured source archive omits an inventory leaf")
            data = archive.extractfile(members[name]).read()
            V.require(len(data) == leaf["sizeBytes"] and sha(data) == leaf["sha256"],
                      "captured source leaf differs from its exact inventory")
            result[name] = data
        V.require(set(result) == set(members), "captured source archive/inventory coverage mismatch")
    for patch in project["patches"]:
        V.apply_patch_bytes(V.bound(patch, fetch), result)
    V.require(set(result) == set(verified) and all(
        sha(data) == verified[name]["sha256"] and len(data) == verified[name]["sizeBytes"]
        for name, data in result.items()), "effective source leaves differ from verified patched inventory")
    return result


def effective_guest_dependencies(framework, projects, fetch, baseline_dependencies=()):
    commits = {name: project["commit"] for name, project in projects.items()}
    resolved_data = source_project_data(framework, fetch, commits)["vminitd/Package.resolved"]
    resolved = V.parse(resolved_data)
    dependencies = []
    for pin in resolved["pins"]:
        identity, revision = pin["identity"], pin["state"]["revision"]
        V.require(V.re.fullmatch("[a-f0-9]{40}", revision) is not None and
                  pin["location"].startswith("https://github.com/"), "invalid effective guest pin")
        dependency = dict(identity=identity, location=pin["location"], revision=revision,
                          version=pin["state"].get("version", ""))
        if identity in projects:
            V.require(projects[identity]["commit"] == revision,
                      "effective guest pin differs from captured source project: " + identity)
        else:
            V.require(dependency in baseline_dependencies,
                      "resolved-only guest pin lacks its exact retained baseline: " + identity)
        dependencies.append(dependency)
    identities = [item["identity"] for item in dependencies]
    V.require(dependencies and len(set(identities)) == len(identities), "duplicate or empty effective guest pins")
    return resolved_data, sorted(dependencies, key=lambda item: item["identity"])


def refresh_guest_documents(notices, records, dependencies, projects, fetch, loader_source):
    prefixes = {"guest-swift/" + item["identity"] + "@" + item["revision"] + "/"
                for item in dependencies}
    for record in records:
        if record["category"] == "runtime-guest-license" and not any(
                record["sourcePath"].startswith(prefix) for prefix in prefixes):
            record["category"] = "runtime-upstream-guest-license"
    for dependency in dependencies:
        if dependency["identity"] not in projects:
            prefix = "guest-swift/" + dependency["identity"] + "@" + dependency["revision"] + "/"
            V.require(any(record["category"] == "runtime-guest-license" and record["sourcePath"].startswith(prefix)
                          for record in records), "resolved-only guest pin lacks an exact license receipt")
            continue
        project = projects[dependency["identity"]]
        licenses = [item for item in project["licenses"] if "sourceProject" not in item]
        V.require(licenses, "effective guest source lacks its own license records")
        for item in licenses:
            source_path = ("guest-swift/" + dependency["identity"] + "@" + dependency["revision"] +
                           "/" + V.path(item["sourcePath"]))
            data = V.substantive(item, fetch)
            existing = [record for record in records if record["category"] == "runtime-guest-license"
                        and record["sourcePath"] == source_path]
            if existing:
                V.require(len(existing) == 1 and existing[0]["sha256"] == sha(data) and
                          existing[0]["sizeBytes"] == len(data), "effective guest license receipt differs from captured source")
                continue
            add_document(notices, records, "runtime-guest-license", source_path, data,
                         ["git-object:" + project["identity"] + "@" + project["commit"] + ":" + item["sourcePath"],
                          stable_source_reference(project, loader_source)])


def loader_source_closure_digest(files):
    V.require(len(files) == 21 and "LICENSE" in files and
              all(name.startswith("Guest/HostwrightNetfilter/") for name in files if name != "LICENSE"),
              "Hostwright source closure must contain the retained 20 files and LICENSE")
    records = [dict(path=name, sha256=sha(data), sizeBytes=len(data))
               for name, data in sorted(files.items())]
    return sha(V.canonical(dict(kind="hostwright.runtime-loader-source-closure.v1", files=records)))


def validate_loader_baseline(source_root, baseline_root):
    baseline_root = Path(baseline_root).resolve(strict=True)
    V.require(baseline_root != Path(source_root).resolve(), "loader baseline must be a separate clean ancestor checkout")
    for root in (baseline_root, source_root):
        V.require(not subprocess.check_output(["git", "-C", str(root), "status", "--porcelain=v1", "--untracked-files=all"]),
                  "loader update source and baseline must be clean")
    baseline_head = subprocess.check_output(["git", "-C", str(baseline_root), "rev-parse", "HEAD"], text=True).strip()
    current_head = subprocess.check_output(["git", "-C", str(source_root), "rev-parse", "HEAD"], text=True).strip()
    V.require(baseline_head != current_head and subprocess.run(
        ["git", "-C", str(source_root), "merge-base", "--is-ancestor", baseline_head, current_head],
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0,
        "loader baseline must be a strict ancestor of the current source")
    NOTICES.verify(baseline_root, require_qualified=True)
    for name in (NOTICES_FILE, THIRD_PARTY_INVENTORY, RUNTIME_INVENTORY, SOURCE_DOCUMENTS, CONFIG_PATH, "Package.resolved"):
        V.require(regular(source_root, name).read_bytes() == regular(baseline_root, name).read_bytes(),
                  "loader update template differs from the qualified baseline: " + name)
    return baseline_root


def declared_go_dependencies(module_data, sum_data):
    requires = {}
    in_require = False
    for raw in module_data.decode("utf-8").splitlines():
        line = raw.split("//", 1)[0].strip()
        if not line:
            continue
        if in_require and line == ")":
            in_require = False
            continue
        parts = line.split()
        if not in_require:
            if parts[0] in ("module", "go", "toolchain"):
                V.require(len(parts) == 2, "invalid captured Go module directive")
                continue
            V.require(parts[0] == "require", "unsupported captured Go module directive")
            parts = parts[1:]
            if parts == ["("]:
                in_require = True
                continue
        V.require(len(parts) == 2 and V.re.fullmatch(r"[A-Za-z0-9._~+/-]+", parts[0]) is not None and
                  V.re.fullmatch(r"v[0-9][A-Za-z0-9.+-]*", parts[1]) is not None and
                  parts[0] not in requires, "duplicate or malformed captured Go require directive")
        requires[parts[0]] = parts[1]
    V.require(not in_require and requires, "empty or unterminated captured Go require block")
    checksums = {}
    for line in sum_data.decode("utf-8").splitlines():
        parts = line.split()
        V.require(len(parts) == 3 and V.re.fullmatch(r"h1:[A-Za-z0-9+/]{43}=", parts[2]) is not None,
                  "invalid captured Go checksum record")
        key = tuple(parts[:2])
        V.require(key not in checksums, "duplicate captured Go checksum record")
        checksums[key] = parts[2]
    result = []
    for module, version in sorted(requires.items()):
        V.require((module, version) in checksums, "declared Go dependency lacks its exact checksum")
        result.append(dict(module=module, version=version, checksum=checksums[(module, version)]))
    return result


def refresh_loader_locks(source_root, runtime, manifest, fetch):
    """Derive new loader lock bindings from the fully verified captured source."""
    hostwright = next((project for project in manifest["sourceProjects"]
                       if project["identity"] == manifest["loader"]["project"]), None)
    V.require(hostwright is not None and hostwright["commit"] == manifest["sourceCommit"],
              "loader update lacks its exact captured source commit")
    leaves = source_project_data(hostwright, fetch,
                                {project["identity"]: project["commit"] for project in manifest["sourceProjects"]})
    names = {name for name in leaves if name.startswith("Guest/HostwrightNetfilter/")}
    V.require(len(names) == 20 and names == set(runtime["retainedLoaderSourceFiles"]),
              "loader update changes the admitted 20-file source scope")
    updated = copy.deepcopy(runtime)
    updated["retainedLoaderSourceFiles"] = {}
    for name in sorted(names):
        data = regular(source_root, name).read_bytes()
        V.require(data == leaves[name], "loader update differs from captured source: " + name)
        updated["retainedLoaderSourceFiles"][name] = sha(data)
    for name, field in (("go.mod", "goModuleSHA256"), ("go.sum", "goSumSHA256")):
        updated[field] = sha(leaves["Guest/HostwrightNetfilter/" + name])
    updated["goDependencies"] = declared_go_dependencies(
        leaves["Guest/HostwrightNetfilter/go.mod"], leaves["Guest/HostwrightNetfilter/go.sum"])
    return updated


def refresh_go_documents(notices, records, dependencies, loader, projects, fetch, loader_source, baseline_dependencies):
    captured = {tuple(item["buildInfo"]): projects[item["project"]]
                for item in loader["modules"] if len(item["buildInfo"]) == 3}
    baseline = {(item["module"], item["version"], item["checksum"]) for item in baseline_dependencies}
    prefixes = ["guest-go/" + item["module"] + "@" + item["version"] + "/" for item in dependencies]
    for record in records:
        if record["category"] == "runtime-go-license" and not any(
                record["sourcePath"].startswith(prefix) for prefix in prefixes):
            record["category"] = "runtime-upstream-go-license"
    for dependency, prefix in zip(dependencies, prefixes):
        key = (dependency["module"], dependency["version"], dependency["checksum"])
        if key not in captured:
            V.require(key in baseline and any(record["category"] == "runtime-go-license" and record["sourcePath"].startswith(prefix)
                          for record in records), "resolved-only Go pin lacks an exact license receipt")
            continue
        project = captured[key]
        documents = {item["sourcePath"]: item for item in project["licenses"] + project["notices"]
                     if "sourceProject" not in item}
        V.require(documents, "captured Go source lacks its own license records")
        for source_path, item in sorted(documents.items()):
            path = prefix + V.path(source_path)
            data = V.substantive(item, fetch)
            existing = [record for record in records if record["category"] == "runtime-go-license"
                        and record["sourcePath"] == path]
            if existing:
                V.require(len(existing) == 1 and existing[0]["sha256"] == sha(data) and
                          existing[0]["sizeBytes"] == len(data), "Go license receipt differs from captured source")
                continue
            add_document(notices, records, "runtime-go-license", path, data,
                         ["git-object:" + project["identity"] + "@" + project["commit"] + ":" + source_path,
                          stable_source_reference(project, loader_source)])


def verify_root_guest_bindings(source_root, third_party, runtime, manifest, fetch, notice_root=None):
    """Require current host locks and loader sources to agree with retained records."""
    NOTICES.verify(source_root if notice_root is None else notice_root, require_qualified=False)
    resolved = regular(source_root, "Package.resolved").read_bytes()
    V.require(sha(resolved) == third_party["resolvedSHA256"],
              "root Package.resolved differs from its exact host dependency inventory")
    head = subprocess.check_output(
        ["git", "-C", str(Path(source_root).resolve()), "rev-parse", "HEAD"], text=True).strip()
    V.require(head == manifest["sourceCommit"], "source root HEAD differs from the prepared runtime source commit")
    status = subprocess.check_output(
        ["git", "-C", str(Path(source_root).resolve()), "status", "--porcelain=v1", "--untracked-files=all"])
    V.require(not status, "source root must be clean before qualifying runtime inventory")
    hostwright = next((project for project in manifest["sourceProjects"]
                       if project["identity"] == manifest["loader"]["project"]), None)
    V.require(hostwright is not None and hostwright["commit"] == manifest["sourceCommit"],
              "prepared loader source revision differs from the accepted source commit")
    retained = runtime["retainedLoaderSourceFiles"]
    V.require(len(retained) == 20, "retained loader source inventory is incomplete")
    source_leaves = source_project_data(hostwright, fetch,
                                       {project["identity"]: project["commit"] for project in manifest["sourceProjects"]})
    loader_source_bytes = {}
    for name, digest in retained.items():
        data = regular(source_root, name).read_bytes()
        V.require(sha(data) == digest and name in source_leaves and sha(source_leaves[name]) == digest,
                  "root loader source differs from the prepared exact source tree: " + name)
        loader_source_bytes[name] = data
    license_name = "LICENSE"
    license_data = regular(source_root, license_name).read_bytes()
    license_records = [record for record in hostwright["licenses"] + hostwright["notices"]
                       if record["sourcePath"] == license_name]
    V.require(license_name in source_leaves and source_leaves[license_name] == license_data and
              license_records and all(record["sha256"] == sha(license_data) and
                                      record["sizeBytes"] == len(license_data)
                                      for record in license_records),
              "root Hostwright license differs from the exact captured source license")
    loader_source_bytes[license_name] = license_data
    for name, field in (("Guest/HostwrightNetfilter/go.mod", "goModuleSHA256"),
                        ("Guest/HostwrightNetfilter/go.sum", "goSumSHA256")):
        data = regular(source_root, name).read_bytes()
        V.require(sha(data) == runtime[field] and name in source_leaves and sha(source_leaves[name]) == sha(data),
                  "root Go dependency lock differs from the prepared exact source tree: " + name)
    loader_digest = loader_source_closure_digest(loader_source_bytes)
    return dict(loaderSourceSHA256=loader_digest, loaderSourceFiles=loader_source_bytes)


def stable_source_reference(project, hostwright_source_sha256):
    """Return a content-addressed source reference without inventory/manifest cycles."""
    if project["identity"] == "hostwright":
        return "prepared-local-source-coverage:hostwright-loader-source+LICENSE#sha256=" + hostwright_source_sha256
    archive = project["archive"]
    return ("prepared-local-source-coverage:runtime-provenance/" + archive["path"] +
            "#sha256=" + archive["sha256"] + "&sizeBytes=" + str(archive["sizeBytes"]))


def kernel_source_references(kernel_commit, recipe_revision):
    V.require(all(V.re.fullmatch("[a-f0-9]{40}", value)
                  for value in (kernel_commit, recipe_revision)), "invalid kernel source or recipe revision")
    return [
        "https://cdn.kernel.org/pub/linux/kernel/v6.x/linux-6.18.55.tar.xz",
        "https://git.kernel.org/pub/scm/linux/kernel/git/stable/linux.git/commit/?id=" + kernel_commit,
        "git-blob:hostwright:" + recipe_revision + ":" + KERNEL_RECIPE_PATH,
    ]


def qualified_loader_build_settings(loader_data):
    settings = V.go_build_settings(loader_data)
    V.require(settings.get("GOOS") == "linux" and settings.get("GOARCH") == "arm64" and
              settings.get("CGO_ENABLED") == "0",
              "Go binary build settings differ from the authenticated target environment")
    return settings


def kernel_tool_versions(manifest, config, fetch):
    compilers = [tool for tool in manifest["toolchain"]
                 if tool["executable"] == manifest["kernel"]["compiler"]]
    V.require(len(compilers) == 1, "missing or ambiguous kernel compiler evidence")
    options = {}
    for line in config.decode("utf-8").splitlines():
        if line.startswith("CONFIG_") and "=" in line:
            key, value = line.split("=", 1)
            V.require(key not in options, "duplicate kernel configuration option")
            options[key] = value
    compiler = V.substantive(compilers[0]["version"], fetch).decode("utf-8").strip()
    banner = compiler.partition("\n")[0]
    V.require(banner and options.get("CONFIG_CC_VERSION_TEXT") == json.dumps(banner, ensure_ascii=False),
              "kernel compiler version evidence differs from embedded configuration")
    families = [family for family in ("BFD", "LLD") if options.get("CONFIG_LD_IS_" + family) == "y"]
    V.require(len(families) == 1, "missing or ambiguous kernel linker family")
    family = families[0]
    version_key = "CONFIG_LD_VERSION" if family == "BFD" else "CONFIG_LLD_VERSION"
    encoded_version = options.get(version_key, "")
    V.require(encoded_version.isdecimal() and int(encoded_version) > 0, "missing kernel linker version")
    pattern = (r"^GNU ld (?:\([^\n]*\) )?(\d+)\.(\d+)(?:\.(\d+))?(?:\s|$)" if family == "BFD" else
               r"^LLD (\d+)\.(\d+)(?:\.(\d+))?(?:\s|$)")
    names = {"ld", "ld.bfd"} if family == "BFD" else {"ld.lld", "lld"}
    linkers = []
    for tool in manifest["toolchain"]:
        if Path(tool["executablePath"]).name not in names:
            continue
        version = V.substantive(tool["version"], fetch).decode("utf-8").strip()
        match = V.re.match(pattern, version)
        if match and sum(int(part or 0) * scale for part, scale in
                         zip(match.groups(), (10000, 100, 1))) == int(encoded_version):
            linkers.append(version)
    V.require(len(linkers) == 1, "missing or ambiguous kernel linker version evidence")
    return dict(compiler=compiler, linker=linkers[0])


def remove_generated_runtime_documents(notices, records):
    """Remove prior generated runtime-source sections before rebuilding them."""
    generated = [record for record in records if record["sourcePath"].startswith("runtime-source/")]
    ranges = []
    for record in generated:
        heading = ("\n\n--- " + record["sourcePath"] + " ---\n").encode()
        start = record["offsetBytes"] - len(heading)
        end = record["offsetBytes"] + record["sizeBytes"]
        V.require(start >= 0 and end <= len(notices) and notices[start:record["offsetBytes"]] == heading and
                  sha(notices[record["offsetBytes"]:end]) == record["sha256"],
                  "generated runtime notice differs from its indexed bytes")
        ranges.append((start, end))
    ranges.sort()
    for previous, current in zip(ranges, ranges[1:]):
        V.require(previous[1] <= current[0], "overlapping generated runtime notice sections")
    output = bytearray()
    cursor = 0
    for start, end in ranges:
        output.extend(notices[cursor:start])
        cursor = end
    output.extend(notices[cursor:])
    preserved = []
    for record in records:
        if record["sourcePath"].startswith("runtime-source/"):
            continue
        updated = dict(record)
        removed = sum(end - start for start, end in ranges if end <= record["offsetBytes"])
        updated["offsetBytes"] = record["offsetBytes"] - removed
        preserved.append(updated)
    return output, preserved


def verify_committed_outputs(source_root, generated):
    """Require committed qualified inventory and public docs to match fresh proof."""
    committed_data = regular(source_root, RUNTIME_INVENTORY).read_bytes()
    committed = V.parse(committed_data)
    V.require(committed_data == V.canonical(committed) and committed.get("status") == "qualified" and
              V.re.fullmatch("[a-f0-9]{40}", committed.get("retainedLoaderSourceRevision", "")) is not None,
              "committed runtime inventory is not a canonical qualified inventory")
    expected = V.parse(generated[RUNTIME_INVENTORY])
    # This records the historical loader qualification revision; current source bytes
    # are independently checked above.
    expected["retainedLoaderSourceRevision"] = committed["retainedLoaderSourceRevision"]
    V.require(V.canonical(expected) == committed_data,
              "committed runtime inventory differs from freshly verified runtime evidence")
    for generated_path, root_path in (
        (NOTICES_FILE, NOTICES_FILE),
        (THIRD_PARTY_INVENTORY, THIRD_PARTY_INVENTORY),
        (SOURCE_DOCUMENTS, SOURCE_DOCUMENTS),
        (CONFIG_PATH, CONFIG_PATH),
    ):
        V.require(generated_path in generated and
                  regular(source_root, root_path).read_bytes() == generated[generated_path],
                  "committed runtime notices/source documents differ from verified runtime evidence: " + root_path)
    return committed_data


def add_document(notices, records, category, source_path, data, source_paths):
    V.require(data and source_paths, "empty runtime source document or provenance")
    heading = ("\n\n--- " + source_path + " ---\n").encode()
    notices.extend(heading)
    offset = len(notices)
    notices.extend(data)
    records.append(dict(category=category, offsetBytes=offset, sha256=sha(data),
                        sizeBytes=len(data), sourcePath=source_path,
                        sourcePaths=sorted(set(source_paths))))


def bind_notice_digests(notices, third_party, runtime):
    digest = sha(bytes(notices))
    third_party["noticesSHA256"] = digest
    runtime["noticesSHA256"] = digest
    documents = [document for dependency in third_party["dependencies"]
                 for document in dependency["documents"]] + third_party["runtimeDocuments"]
    for document in documents:
        start = document["offsetBytes"]
        end = start + document["sizeBytes"]
        V.require(0 <= start <= end <= len(notices) and sha(notices[start:end]) == document["sha256"],
                  "notice document offset or digest mismatch")
    V.require(runtime["noticesSHA256"] == third_party["noticesSHA256"],
              "runtime and third-party notice digests disagree")
    return digest


def payload_file_records(manifest, payloads, loader_path):
    expected = {V.path(record["path"]): record for record in manifest["payloads"]}
    V.require(len(expected) == len(manifest["payloads"]) and set(expected) == set(payloads),
              "runtime payload file coverage differs from the verified manifest")
    records = []
    for path, record in sorted(expected.items()):
        data = payloads[path]
        V.require(sha(data) == record["sha256"] and len(data) == record["sizeBytes"],
                  "runtime payload bytes differ from the verified manifest: " + path)
        records.append(dict(path=path, sha256=record["sha256"], sizeBytes=record["sizeBytes"],
                            mode=0o755 if path == loader_path else 0o644))
    return records


def replace_kernel_configuration(notices, records, config, kernel_sha256):
    config_records = [record for record in records
                      if record["sourcePath"] in {CONFIG_DOC_PATH, PREVIOUS_CONFIG_DOC_PATH}]
    V.require(len(config_records) == 1, "existing runtime notice inventory lacks one kernel configuration")
    config_record = config_records[0]
    start = config_record["offsetBytes"]
    end = start + config_record["sizeBytes"]
    old_header = ("\n--- " + config_record["sourcePath"] + " ---\n").encode()
    new_header = ("\n--- " + CONFIG_DOC_PATH + " ---\n").encode()
    header_start = start - len(old_header)
    V.require(header_start >= 0 and notices[header_start:start] == old_header and
              sha(notices[start:end]) == config_record["sha256"],
              "existing kernel configuration notice does not match its inventory")
    notices = notices[:header_start] + bytearray(new_header) + bytearray(config) + notices[end:]
    delta = len(new_header) + len(config) - (end - header_start)
    config_record.update(sourcePath=CONFIG_DOC_PATH, offsetBytes=header_start + len(new_header),
                         sha256=sha(config), sizeBytes=len(config),
                         sourcePaths=["embedded-IKCFG_ST:sha256:" + kernel_sha256])
    for record in records:
        if record is not config_record and record["offsetBytes"] >= end:
            record["offsetBytes"] += delta

    return notices


def regenerate(prepared_root, source_root, loader_baseline_root=None):
    manifest, prepared_inventory, manifest_data, payloads, fetch, verification = verify_prepared_evidence(prepared_root)
    third_party = read_json(source_root, THIRD_PARTY_INVENTORY)
    runtime = read_json(source_root, RUNTIME_INVENTORY)
    baseline_go_dependencies = copy.deepcopy(runtime["goDependencies"])
    notices = bytearray(regular(source_root, NOTICES_FILE).read_bytes())
    notice_root = None
    if loader_baseline_root is not None:
        notice_root = validate_loader_baseline(source_root, loader_baseline_root)
        runtime = refresh_loader_locks(source_root, runtime, manifest, fetch)
    guest_bindings = verify_root_guest_bindings(source_root, third_party, runtime, manifest, fetch, notice_root)
    notices, preserved_runtime_documents = remove_generated_runtime_documents(
        notices, third_party["runtimeDocuments"])
    third_party["runtimeDocuments"] = preserved_runtime_documents

    # Replace only the stale embedded kernel configuration document; retain all
    # host and pre-existing runtime notice bytes and their source attribution.
    config = V.substantive(manifest["kernel"]["config"], fetch)
    notices = replace_kernel_configuration(notices, third_party["runtimeDocuments"], config,
                                           manifest["kernel"]["outputSHA256"])

    projects = {project["identity"]: project for project in manifest["sourceProjects"]}
    framework = projects["containerization"]
    resolved_data, guest_dependencies = effective_guest_dependencies(framework, projects, fetch,
                                                                     runtime["guestDependencies"])
    refresh_guest_documents(notices, third_party["runtimeDocuments"], guest_dependencies,
                            projects, fetch, guest_bindings["loaderSourceSHA256"])
    refresh_go_documents(notices, third_party["runtimeDocuments"], runtime["goDependencies"],
                         manifest["loader"], projects, fetch, guest_bindings["loaderSourceSHA256"], baseline_go_dependencies)
    license_documents = {}
    for identity in ASSETS:
        V.require(identity in manifest["licensing"], "runtime manifest lacks a licensed asset: " + identity)
        for mapping in manifest["licensing"][identity]:
            project = projects[mapping["project"]]
            V.require(mapping["spdx"] == project["spdx"], "runtime project SPDX mapping changed")
            for field in ("licenses", "notices"):
                expected_paths = set(mapping[field])
                actual_records = {record["path"]: record for record in project[field]}
                V.require(expected_paths == set(actual_records),
                          "runtime license mapping differs from captured project documents")
                for evidence_path in sorted(expected_paths):
                    item = actual_records[evidence_path]
                    data = V.substantive(item, fetch)
                    key = (project["identity"], item["sourcePath"], item["sha256"])
                    license_documents.setdefault(key, dict(project=project, item=item, data=data,
                                                           assets=set(), categories=set()))
                    license_documents[key]["assets"].add(identity)
                    license_documents[key]["categories"].add(field)

    records = third_party["runtimeDocuments"]
    for (project_identity, source_name, document_hash), entry in sorted(license_documents.items()):
        project, item, data = entry["project"], entry["item"], entry["data"]
        expected_hash = (item["sha256"], item["sizeBytes"])
        V.require((sha(data), len(data)) == expected_hash and document_hash == item["sha256"],
                  "captured runtime license bytes mismatch")
        kind = "kernel" if "kata-linux-kernel" in entry["assets"] else (
            "loader" if "hostwright-netfilter-loader" in entry["assets"] else "native")
        if project_identity == "hostwright":
            hostwright_source = guest_bindings["loaderSourceSHA256"]
            output_path = "runtime-source/hostwright-loader-source+LICENSE/" + source_name
            source_paths = ["git-object:hostwright-loader-source+LICENSE#sha256=" + hostwright_source]
        else:
            output_path = "runtime-source/" + project_identity + "@" + project["commit"] + "/" + source_name
            source_paths = ["git-object:" + project_identity + "@" + project["commit"] + ":" + source_name,
                            stable_source_reference(project, guest_bindings["loaderSourceSHA256"])]
        add_document(notices, records, "runtime-" + kind + "-license", output_path, data, source_paths)

    third_party["runtimeDocuments"] = records
    bind_notice_digests(notices, third_party, runtime)

    kernel_path = manifest["kernel"]["payloadPath"]
    loader_path = manifest["loader"]["path"]
    oci_prefix = "share/hostwright/containerization/vminit/"
    oci_paths = sorted(name for name in payloads if name.startswith(oci_prefix))
    V.require({kernel_path, loader_path} <= set(payloads) and len(oci_paths) == 5,
              "runtime payload inventory is incomplete")
    oci_prefix_blob = oci_prefix + "blobs/sha256/"
    index = V.parse(payloads[oci_prefix + "index.json"])
    V.require(len(index.get("manifests", [])) == 1, "OCI index does not identify one direct image manifest")
    descriptor = index["manifests"][0]
    descriptor_digest = descriptor["digest"].removeprefix("sha256:")
    oci_manifest_path = oci_prefix_blob + descriptor_digest
    V.require(oci_manifest_path in payloads and descriptor["size"] == len(payloads[oci_manifest_path]) and
              sha(payloads[oci_manifest_path]) == descriptor_digest,
              "direct OCI image manifest descriptor differs from the retained payload")
    oci_manifest = V.parse(payloads[oci_manifest_path])
    config_digest = oci_manifest["config"]["digest"].removeprefix("sha256:")
    layer_digest = oci_manifest["layers"][0]["digest"].removeprefix("sha256:")
    kernel_data = payloads[kernel_path]
    loader_data = payloads[loader_path]
    V.require(sha(kernel_data) == manifest["kernel"]["outputSHA256"] and
              sha(loader_data) == manifest["loader"]["outputSHA256"], "runtime payload digest mismatch")

    current_assets = {asset["identity"]: asset for asset in runtime["assets"]}
    V.require(set(current_assets) == set(ASSETS), "root runtime inventory asset set changed")
    source_evidence = {}
    signature_path = "upstream/kernel-source-signature.json"
    signature_data = regular(prepared_root, signature_path).read_bytes()
    signature = V.parse(signature_data)
    V.require(signature.get("signatureVerified") is True and signature.get("exitStatus") == 0 and
              signature.get("archiveSHA256") == "f410638061a165c12f42ab871d2f3fcd525515359b5faeee80969cff84524df9" and
              signature.get("fingerprint") == "647F28654894E3BD457199BE38DBBDC86092693E",
              "retained kernel source signature does not bind the recorded upstream archive")
    for identity in ASSETS:
        refs = []
        if identity == "kata-linux-kernel":
            refs.append("prepared-local-source-coverage:" + signature_path +
                        "#archiveSHA256=" + signature["archiveSHA256"] +
                        "&fingerprint=" + signature["fingerprint"])
        for mapping in manifest["licensing"][identity]:
            project = projects[mapping["project"]]
            refs.append(stable_source_reference(project, guest_bindings["loaderSourceSHA256"]))
        source_evidence[identity] = sorted(set(refs))

    asset_values = {
        "kata-linux-kernel": (kernel_path, sha(kernel_data), len(kernel_data)),
        "apple-vminit-oci": (oci_manifest_path, sha(payloads[oci_manifest_path]), len(payloads[oci_manifest_path])),
        "hostwright-netfilter-loader": (loader_path, sha(loader_data), len(loader_data)),
    }
    for identity, (path, digest, size) in asset_values.items():
        asset = current_assets[identity]
        asset.update(payloadPaths=([path] if identity != "apple-vminit-oci" else oci_paths),
                     sha256=digest, sizeBytes=size,
                     licenseExpression=next(row["licenseExpression"] for row in prepared_inventory["assets"]
                                            if row["identity"] == identity),
                     status="qualified", blockers=[],
                     sourceDistributionEvidence=source_evidence[identity])

    # Refresh root build identities from the exact verified payloads and retained
    # compiler/build records after full offline source and license verification.
    runtime.update(
        frameworkVersion=runtime["frameworkVersion"], frameworkRevision=framework["commit"],
        initImageReference="untagged@sha256:" + sha(payloads[oci_manifest_path]),
        initImageConfigurationSHA256=config_digest, initImageLayerSHA256=layer_digest,
        guestResolvedSHA256=sha(resolved_data),
        guestDependencies=guest_dependencies,
        retainedLoaderSourceRevision=manifest["loader"]["moduleRevisions"].get(
            manifest["loader"]["project"], manifest["sourceCommit"]),
        retainedLoaderBinarySHA256=sha(loader_data),
        retainedLoaderLinkedModules=[],
        status="qualified",
    )
    version, modules = V.go_build_info(loader_data)
    runtime["goVersion"] = version
    go_deps = {(item["module"], item["version"]): item for item in runtime["goDependencies"]}
    linked = []
    for module in modules:
        if len(module) != 3:
            continue
        key = (module[0], module[1])
        V.require(key in go_deps and go_deps[key]["checksum"] == module[2],
                  "Go binary module metadata differs from the retained dependency lock")
        linked.append(copy.deepcopy(go_deps[key]))
    V.require(len(linked) == 6, "Go runtime metadata lacks its exact six linked modules")
    runtime["retainedLoaderLinkedModules"] = sorted(linked, key=lambda item: item["module"])
    runtime["retainedLoaderBuildSettings"] = qualified_loader_build_settings(loader_data)
    tool_versions = kernel_tool_versions(manifest, config, fetch)
    kernel_evidence = runtime["kernelSourceEvidence"]
    recipe_revision = V.git_object("blob", regular(source_root, KERNEL_RECIPE_PATH).read_bytes())
    kernel_evidence.update(
        actualConfigurationSHA256=sha(config), actualConfigurationSizeBytes=len(config),
        sourceArchiveSHA256="f410638061a165c12f42ab871d2f3fcd525515359b5faeee80969cff84524df9",
        sourceArchiveSizeBytes=154779312,
        sourceArchiveURL="https://cdn.kernel.org/pub/linux/kernel/v6.x/linux-6.18.55.tar.xz",
        recipeRevision=recipe_revision,
        recipePath=KERNEL_RECIPE_PATH,
        recipeRevisionKind="git-blob-sha1",
        compiler=tool_versions["compiler"], linker=tool_versions["linker"],
    )
    current_assets["kata-linux-kernel"]["sourceReferences"] = kernel_source_references(
        projects[manifest["kernel"]["project"]]["commit"], recipe_revision)
    runtime.pop("kernelArchiveURL", None)
    runtime.pop("kernelArchiveSHA256", None)
    runtime["payloadFiles"] = payload_file_records(manifest, payloads, loader_path)
    V.require(len(runtime["payloadFiles"]) == 7, "runtime manifest does not contain the exact seven shipped payloads")

    source_documents = read_json(source_root, SOURCE_DOCUMENTS)
    source_configs = [record for record in source_documents
                      if record["path"] in {SOURCE_CONFIG_PATH, PREVIOUS_SOURCE_CONFIG_PATH}]
    V.require(len(source_configs) == 1, "kernel source document index lacks one configuration record")
    source_config = source_configs[0]
    source_config.update(path=SOURCE_CONFIG_PATH, sha256=sha(config), sizeBytes=len(config),
                         url="embedded-IKCFG_ST:sha256:" + manifest["kernel"]["outputSHA256"])

    outputs = {
        NOTICES_FILE: bytes(notices),
        THIRD_PARTY_INVENTORY: V.canonical(third_party),
        RUNTIME_INVENTORY: V.canonical(runtime),
        SOURCE_DOCUMENTS: V.canonical(source_documents),
        CONFIG_PATH: config,
    }
    V.require(sha(outputs[NOTICES_FILE]) == third_party["noticesSHA256"] == runtime["noticesSHA256"],
              "generated notice digest coverage mismatch")
    return outputs, verification


def write_output(output, files):
    V.require(output.is_absolute() and output.parent.is_dir() and not output.exists() and not output.is_symlink(),
              "runtime inventory output must be a new absolute directory")
    with tempfile.TemporaryDirectory(prefix=".runtime-inventory-", dir=output.parent) as temporary:
        stage = Path(temporary) / "output"
        stage.mkdir(mode=0o700)
        for name, data in files.items():
            destination = stage / V.path(name)
            destination.parent.mkdir(parents=True, exist_ok=True)
            destination.write_bytes(data)
        os.rename(stage, output)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--prepared-root", type=Path, required=True)
    parser.add_argument("--source-root", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--loader-baseline-root", type=Path,
                        help="Clean qualified ancestor checkout for a verified loader dependency update")
    args = parser.parse_args()
    V.require(args.prepared_root.is_dir() and not args.prepared_root.is_symlink(), "unsafe prepared provenance root")
    V.require(args.source_root.is_dir() and not args.source_root.is_symlink(), "unsafe source root")
    if args.loader_baseline_root is not None:
        V.require(args.loader_baseline_root.is_dir() and not args.loader_baseline_root.is_symlink(),
                  "unsafe loader baseline root")
    outputs, result = regenerate(args.prepared_root.resolve(), args.source_root.resolve(), args.loader_baseline_root)
    write_output(args.output, outputs)
    print(json.dumps(dict(status="qualified", output=str(args.output),
                          manifestSHA256=result["manifestSHA256"], payloadCount=result["payloadCount"],
                          files=sorted(outputs)), sort_keys=True))
