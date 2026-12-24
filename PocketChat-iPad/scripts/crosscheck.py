#!/usr/bin/env python3
"""Independent syntax checks. Run at the repository root using Python 3.10+.

python -m pip install --target .checks tree-sitter==0.27.0 tree-sitter-swift==0.7.4 openstep-parser==2.0.3 PyYAML==6.0.5
python scripts/crosscheck.py

Only --swift-only limits the checks to Swift. This tool does not invoke the Apple SDK.
"""
import argparse
import json
import os
from pathlib import Path
import plistlib
import sys
from xml.etree import ElementTree

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / ".checks"))
sys.dont_write_bytecode = True

import tree_sitter_swift
from tree_sitter import Language, Parser

APP = "PocketChatIPad"
EXCLUDE = {".checks", ".build", ".git", ".swiftpm", "DerivedData", "node_modules",
           ".venv", "__pycache__", "xcuserdata", ".cache", "build", "PocketCore.xcframework"}


def check(condition, message):
    if not condition:
        raise ValueError(message)


def discover():
    for directory, folders, files in os.walk(ROOT):
        folders[:] = sorted(name for name in folders if name not in EXCLUDE)
        for filename in sorted(files):
            yield Path(directory, filename)


def engine_source(content, rust, package=False):
    """Check both iOS 26 app and macOS SwiftPM compilation branches."""
    flags = {"canImport(PocketCoreFFI)": rust, "!canImport(PocketCoreFFI)": not rust,
             "canImport(CryptoKit)": True, "os(iOS)": not package,
             "compiler(>=6.2)": True, "SWIFT_PACKAGE": package, "!SWIFT_PACKAGE": not package,
             "POCKET_EXPECT_RUST && !canImport(PocketCoreFFI)": False,
             "POCKET_EXPECT_SWIFT && canImport(PocketCoreFFI)": False}
    output, stack = [], []
    active = True
    for line in content.decode().splitlines():
        keyword, _, arg = line.strip().partition(" ")
        if keyword == "#if":
            stack.append((active, flags[arg], False))
            active = active and flags[arg]
        elif keyword in ("#else", "#elseif"):
            parent, taken, seen_else = stack[-1]
            check(not seen_else, "Unexpected conditional after #else")
            enabled = not taken and (keyword == "#else" or flags[arg])
            stack[-1] = parent, taken or enabled, keyword == "#else"
            active = parent and enabled
        elif keyword == "#endif":
            active = stack.pop()[0]
        elif active:
            output.append(line)
            continue
        output.append("")
    check(not stack, "Missing #endif")
    selected = "\n".join(output)
    if not rust:
        check("import PocketCore" not in selected and "PocketCore." not in selected,
              "Swift fallback contains a Rust reference")
    return selected.encode()


def swift_grammar(files):
    sources = [path for path in files if path.suffix == ".swift"]
    check(ROOT / "Package.swift" in sources and len(sources) > 1, "Swift sources missing")
    parser = Parser(Language(tree_sitter_swift.language()))
    errors = []
    variants = 0
    for path in sources:
        content = path.read_bytes()
        check(content.decode("utf-8").strip(), f"Empty file {path}")
        if path == ROOT / "RustCore/PocketCore.swift":
            # tree-sitter-swift 0.7.4 rejects the keyword "private" in this
            # underscored attribute. Keep source offsets and all declarations.
            attr = b"@_documentation(visibility: private)"
            print(f"UniFFI parser compatibility: neutralizing {content.count(attr)} documentation attributes in memory")
            content = content.replace(attr, b" " * len(attr))
        if path.relative_to(ROOT).parts[0] in (APP, "Tests") and b"#if" in content:
            portable = "Portable" in path.parts or "Tests" in path.parts
            for package in ((False, True) if portable else (False,)):
                for rust in (False, True):
                    selected = engine_source(content, rust, package)
                    if not selected.strip():
                        continue
                    check(not parser.parse(selected).root_node.has_error,
                          f"{path}: invalid syntax with rust={rust}, swift_package={package}")
                    variants += 1
        tree = parser.parse(content)
        root = tree.root_node
        if not root.has_error:
            continue
        nodes = [root]
        failures = []
        while nodes:
            node = nodes.pop()
            if node.is_missing or node.is_error:
                line, column = node.start_point
                kind = "missing" if node.is_missing else "unexpected"
                failures.append(f"{path.relative_to(ROOT)}:{line + 1}:{column + 1} "
                                f"{kind} {node.type} near {node.text[:96]!r}")
            if node.has_error:
                nodes.extend(reversed(node.children))
        errors.extend(failures or [f"{path.relative_to(ROOT)} syntax error"])
    check(not errors, "\n".join(errors))
    print(f"PASS Swift grammar: {len(sources)} files including Package.swift + {variants} selected engine variants, zero ERROR/MISSING nodes")


def unique_mapping(pairs):
    mapping = {}
    for key, value in pairs:
        check(key not in mapping, f"Duplicate key {key!r}")
        mapping[key] = value
    return mapping


def projects(files):
    from openstep_parser import OpenStepDecoder
    import yaml

    class StrictLoader(yaml.SafeLoader):
        def construct_mapping(self, node, deep=False):
            self.flatten_mapping(node)
            return unique_mapping(self.construct_pairs(node, deep=deep))

    bundle = ROOT / (APP + ".xcodeproj")
    with (bundle / "project.pbxproj").open(encoding="utf-8-sig") as stream:
        project = OpenStepDecoder.ParseFromFile(stream)
    objects = project["objects"]
    root = objects[project["rootObject"]]
    check(root["isa"] == "PBXProject", "Invalid rootObject")
    targets = {key: objects[key]["name"] for key in root["targets"]}
    check(APP in targets.values(), "Application target missing from PBXProject")
    with (ROOT / "project.yml").open(encoding="utf-8-sig") as stream:
        spec = yaml.load(stream, Loader=StrictLoader)
    check(spec["name"] == APP, "XcodeGen project name differs")
    check(spec["targets"][APP]["type"] == "application", "XcodeGen app target has incorrect type")
    check(spec["targets"][APP]["platform"] == "iOS", "XcodeGen platform differs")
    check(set(spec["targets"]) == set(targets.values()), "XcodeGen and PBX target lists differ")
    base = spec["settings"]["base"]
    for target_id, name in targets.items():
        configs = objects[objects[target_id]["buildConfigurationList"]]["buildConfigurations"]
        for config_id in configs:
            config = objects[config_id]
            for key in ("MARKETING_VERSION", "CURRENT_PROJECT_VERSION"):
                check(str(config["buildSettings"][key]) == str(base[key]),
                      f"{name} {config['name']} {key} differs from project.yml")
    print(f"PASS OpenStep + XcodeGen YAML: {len(objects)} objects, {len(targets)} targets")

    schemes = [p for p in files if p.suffix == ".xcscheme" and bundle in p.parents]
    check(any("xcshareddata" in p.parts for p in schemes), "Missing shared scheme")
    for path in schemes:
        scheme = ElementTree.parse(path).getroot()
        check(scheme.tag == "Scheme", f"Invalid scheme root {path}")
        refs = scheme.findall(".//BuildableReference")
        check(refs, f"No buildable references in {path}")
        for ref in refs:
            key = ref.attrib["BlueprintIdentifier"]
            check(targets.get(key) == ref.attrib["BlueprintName"], f"Broken {key} reference in {path}")
            check(ref.attrib["ReferencedContainer"] == "container:" + bundle.name, f"Wrong container in {path}")
    print(f"PASS scheme XML: {len(schemes)} shared project scheme(s), targets resolved")


def resources(files):
    plists = [p for p in files if p.suffix in {".plist", ".xcprivacy", ".entitlements"}]
    for name in ("Info.plist", "PrivacyInfo.xcprivacy", APP + ".entitlements"):
        check(any(p.name == name for p in plists), f"Missing {name}")
    for path in plists:
        data = path.read_bytes()
        root = ElementTree.fromstring(data)
        check(root.tag == "plist" and len(root) == 1 and root[0].tag == "dict", f"Invalid plist root {path}")
        for dictionary in root.iter("dict"):
            children = list(dictionary)
            check(len(children) % 2 == 0 and all(node.tag == "key" for node in children[::2]),
                  f"Unpaired plist keys in {path}")
            unique_mapping((node.text, None) for node in children[::2])
        values = plistlib.loads(data)
        if path.name == "Info.plist" and "CFBundlePackageType" in values:
            check(values["CFBundlePackageType"] == "APPL", "Invalid application package type")
        if path.suffix == ".xcprivacy":
            check(isinstance(values.get("NSPrivacyAccessedAPITypes"), list),
                  "Expected privacy API declarations")
            for entry in values["NSPrivacyAccessedAPITypes"]:
                check(entry["NSPrivacyAccessedAPIType"] and entry["NSPrivacyAccessedAPITypeReasons"],
                      "An API declaration lacks a reason")
    print(f"PASS XML + plistlib: {len(plists)} plists, including entitlements and privacy declarations")

    catalogs = [p for p in files if p.name == "Contents.json" and "Assets.xcassets" in p.parts]
    check(catalogs, "Missing Assets.xcassets")
    for path in catalogs:
        doc = json.loads(path.read_text(encoding="utf-8-sig"), object_pairs_hook=unique_mapping)
        check(doc["info"]["version"] == 1, f"Bad asset catalog version {path}")
        for image in doc.get("images", []):
            if "filename" in image:
                check((path.parent / image["filename"]).is_file(), f"Missing image in {path}")
    print(f"PASS asset JSON: {len(catalogs)} catalogs and sets")


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--swift-only", action="store_true", help="Parse all Swift sources only")
    options = cli.parse_args()
    files = tuple(discover())
    checks = [swift_grammar] if options.swift_only else [swift_grammar, projects, resources]
    failed = False
    for run in checks:
        try:
            run(files)
        except Exception as exc:
            failed = True
            print(f"FAIL {run.__name__}: {type(exc).__name__}: {exc}", file=sys.stderr)
    return int(failed)


if __name__ == "__main__":
    sys.exit(main())
