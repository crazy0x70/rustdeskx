#!/usr/bin/env python3
"""Validate and inject a RustDeskX release version across repository manifests."""

from __future__ import annotations

import argparse
import pathlib
import re
import shutil
import subprocess
import sys
import tempfile
from typing import Callable

VERSION_RE = re.compile(r"^[0-9]+\.[0-9]+\.[0-9]+\Z")
BUILD_NUMBER_RE = re.compile(r"^[1-9][0-9]*\Z")

TARGET_FILES = (
    "Cargo.toml",
    "Cargo.lock",
    "libs/portable/Cargo.toml",
    "libs/portable/Cargo.lock",
    "server/Cargo.toml",
    "server/Cargo.lock",
    "flutter/pubspec.yaml",
    "res/rpm-flutter.spec",
    "res/rpm-flutter-suse.spec",
    "res/PKGBUILD",
    "appimage/AppImageBuilder-x86_64.yml",
    "appimage/AppImageBuilder-aarch64.yml",
)

OPTIONAL_VERSION_RS_FILES = (
    "src/version.rs",
    "server/src/version.rs",
)

SELF_TEST_EXTRA_FILES = (
    "flutter/pubspec.lock",
    "flutter/lib/common.dart",
    "flutter/lib/common/widgets/dialog.dart",
)


def default_repo_root() -> pathlib.Path:
    return pathlib.Path(__file__).resolve().parents[2]


def split_eol(line: str) -> tuple[str, str]:
    if line.endswith("\r\n"):
        return line[:-2], "\r\n"
    if line.endswith("\n"):
        return line[:-1], "\n"
    return line, ""


def validate_inputs(version: str | None, build_number: str) -> None:
    if version is None or not VERSION_RE.match(version):
        raise ValueError("version must look like 0.1.0 and must not include leading v")
    if all(int(part) == 0 for part in version.split(".")):
        raise ValueError("version must not be 0.0.0")
    if not BUILD_NUMBER_RE.match(build_number):
        raise ValueError("build-number must be a positive integer (^[1-9][0-9]*$)")


def rewrite_cargo_toml(content: str, rel_path: str, version: str) -> str:
    section: str | None = None
    count = 0
    out_lines: list[str] = []
    header_re = re.compile(r"^\s*\[([^\[\]]+)\]\s*(?:#.*)?\Z")
    ver_re = re.compile(r'^(\s*version\s*=\s*")[^"]+("\s*(?:#.*)?)\Z')

    for line in content.splitlines(keepends=True):
        body, eol = split_eol(line)
        stripped = body.strip()
        if stripped.startswith("[["):
            section = None
            out_lines.append(line)
            continue
        header_match = header_re.match(body)
        if header_match:
            section = header_match.group(1).strip()
            out_lines.append(line)
            continue

        if section == "package":
            ver_match = ver_re.match(body)
            if ver_match:
                out_lines.append(f"{ver_match.group(1)}{version}{ver_match.group(2)}{eol}")
                count += 1
                continue

        out_lines.append(line)

    if count != 1:
        raise RuntimeError(
            f"{rel_path}: expected exactly 1 [package] version entry, found {count}"
        )
    return "".join(out_lines)


def rewrite_cargo_lock(
    content: str, rel_path: str, version: str, packages: tuple[str, ...]
) -> str:
    in_package = False
    current_name: str | None = None
    counts = {pkg: 0 for pkg in packages}
    out_lines: list[str] = []
    name_re = re.compile(r'^name\s*=\s*"([^"]+)"\Z')
    ver_re = re.compile(r'^(\s*version\s*=\s*")[^"]+("\s*)\Z')

    for line in content.splitlines(keepends=True):
        body, eol = split_eol(line)
        stripped = body.strip()

        if stripped == "[[package]]":
            in_package = True
            current_name = None
            out_lines.append(line)
            continue
        if stripped.startswith("["):
            in_package = False
            current_name = None
            out_lines.append(line)
            continue

        if in_package:
            name_match = name_re.match(stripped)
            if name_match:
                current_name = name_match.group(1)
                out_lines.append(line)
                continue
            ver_match = ver_re.match(body)
            if ver_match and current_name in counts:
                out_lines.append(f"{ver_match.group(1)}{version}{ver_match.group(2)}{eol}")
                counts[current_name] += 1
                continue

        out_lines.append(line)

    for pkg, count in counts.items():
        if count != 1:
            raise RuntimeError(
                f"{rel_path}: expected exactly 1 version entry for package {pkg!r}, found {count}"
            )
    return "".join(out_lines)


def rewrite_pubspec_yaml(
    content: str, rel_path: str, version: str, build_number: str
) -> str:
    count = 0
    out_lines: list[str] = []
    ver_re = re.compile(r"^(version:\s*)[^\s#]+(\s*(?:#.*)?)\Z")

    for line in content.splitlines(keepends=True):
        body, eol = split_eol(line)
        ver_match = ver_re.match(body)
        if ver_match:
            out_lines.append(
                f"{ver_match.group(1)}{version}+{build_number}{ver_match.group(2)}{eol}"
            )
            count += 1
        else:
            out_lines.append(line)

    if count != 1:
        raise RuntimeError(
            f"{rel_path}: expected exactly 1 top-level version entry, found {count}"
        )
    return "".join(out_lines)


def rewrite_rpm_spec(content: str, rel_path: str, version: str) -> str:
    count = 0
    out_lines: list[str] = []
    ver_re = re.compile(r"^(Version:[ \t]+)[^\s]+([ \t]*)\Z")

    for line in content.splitlines(keepends=True):
        body, eol = split_eol(line)
        ver_match = ver_re.match(body)
        if ver_match:
            out_lines.append(f"{ver_match.group(1)}{version}{ver_match.group(2)}{eol}")
            count += 1
        else:
            out_lines.append(line)

    if count != 1:
        raise RuntimeError(
            f"{rel_path}: expected exactly 1 Version header, found {count}"
        )
    return "".join(out_lines)


def rewrite_pkgbuild(content: str, rel_path: str, version: str) -> str:
    count = 0
    out_lines: list[str] = []
    ver_re = re.compile(r"^(pkgver=)[^\s#]+(.*)\Z")

    for line in content.splitlines(keepends=True):
        body, eol = split_eol(line)
        ver_match = ver_re.match(body)
        if ver_match:
            out_lines.append(f"{ver_match.group(1)}{version}{ver_match.group(2)}{eol}")
            count += 1
        else:
            out_lines.append(line)

    if count != 1:
        raise RuntimeError(
            f"{rel_path}: expected exactly 1 pkgver assignment, found {count}"
        )
    return "".join(out_lines)


def rewrite_appimage_yml(content: str, rel_path: str, version: str) -> str:
    in_app_dir = False
    in_app_info = False
    app_info_indent = -1
    count = 0
    out_lines: list[str] = []
    ver_re = re.compile(r"^(\s+version:\s*)[^\s#]+(\s*(?:#.*)?)\Z")

    for line in content.splitlines(keepends=True):
        body, eol = split_eol(line)
        stripped = body.strip()
        if not stripped or stripped.startswith("#"):
            out_lines.append(line)
            continue

        indent = len(body) - len(body.lstrip(" "))
        if indent == 0:
            in_app_dir = stripped == "AppDir:"
            in_app_info = False
            app_info_indent = -1
            out_lines.append(line)
            continue

        if in_app_dir:
            if in_app_info and indent <= app_info_indent:
                in_app_info = False
                app_info_indent = -1

            if not in_app_info and stripped == "app_info:":
                in_app_info = True
                app_info_indent = indent
                out_lines.append(line)
                continue

            if in_app_info and indent > app_info_indent:
                ver_match = ver_re.match(body)
                if ver_match:
                    out_lines.append(
                        f"{ver_match.group(1)}{version}{ver_match.group(2)}{eol}"
                    )
                    count += 1
                    continue

        out_lines.append(line)

    if count != 1:
        raise RuntimeError(
            f"{rel_path}: expected exactly 1 AppDir.app_info.version entry, found {count}"
        )
    return "".join(out_lines)


def rewrite_version_rs(content: str, rel_path: str, version: str) -> str:
    count = 0
    out_lines: list[str] = []
    ver_re = re.compile(r'^(\s*pub const VERSION:\s*&str\s*=\s*")[^"]+(";\s*(?://.*)?)\Z')

    for line in content.splitlines(keepends=True):
        body, eol = split_eol(line)
        ver_match = ver_re.match(body)
        if ver_match:
            out_lines.append(f"{ver_match.group(1)}{version}{ver_match.group(2)}{eol}")
            count += 1
        else:
            out_lines.append(line)

    if count != 1:
        raise RuntimeError(
            f"{rel_path}: expected exactly 1 VERSION constant, found {count}"
        )
    return "".join(out_lines)


def apply_version(root: pathlib.Path, version: str, build_number: str) -> None:
    validate_inputs(version, build_number)

    rewriters: list[tuple[str, Callable[[str, str], str]]] = [
        ("Cargo.toml", lambda c, p: rewrite_cargo_toml(c, p, version)),
        ("libs/portable/Cargo.toml", lambda c, p: rewrite_cargo_toml(c, p, version)),
        ("server/Cargo.toml", lambda c, p: rewrite_cargo_toml(c, p, version)),
        (
            "Cargo.lock",
            lambda c, p: rewrite_cargo_lock(
                c, p, version, ("rustdesk", "rustdesk-portable-packer")
            ),
        ),
        (
            "libs/portable/Cargo.lock",
            lambda c, p: rewrite_cargo_lock(
                c, p, version, ("rustdesk-portable-packer",)
            ),
        ),
        (
            "server/Cargo.lock",
            lambda c, p: rewrite_cargo_lock(
                c, p, version, ("rustdeskx-server",)
            ),
        ),
        (
            "flutter/pubspec.yaml",
            lambda c, p: rewrite_pubspec_yaml(c, p, version, build_number),
        ),
        ("res/rpm-flutter.spec", lambda c, p: rewrite_rpm_spec(c, p, version)),
        ("res/rpm-flutter-suse.spec", lambda c, p: rewrite_rpm_spec(c, p, version)),
        ("res/PKGBUILD", lambda c, p: rewrite_pkgbuild(c, p, version)),
        (
            "appimage/AppImageBuilder-x86_64.yml",
            lambda c, p: rewrite_appimage_yml(c, p, version),
        ),
        (
            "appimage/AppImageBuilder-aarch64.yml",
            lambda c, p: rewrite_appimage_yml(c, p, version),
        ),
    ]

    # Compute all updates before writing so partial mutations cannot occur on error.
    staged: list[tuple[pathlib.Path, str]] = []
    for rel_path, rewriter in rewriters:
        full_path = root / rel_path
        if not full_path.is_file():
            raise FileNotFoundError(f"missing target file: {full_path}")
        with full_path.open("r", encoding="utf-8", newline="") as f:
            original = f.read()
        updated = rewriter(original, rel_path)
        staged.append((full_path, updated))

    for rel_path in OPTIONAL_VERSION_RS_FILES:
        full_path = root / rel_path
        if full_path.is_file():
            with full_path.open("r", encoding="utf-8", newline="") as f:
                original = f.read()
            updated = rewrite_version_rs(original, rel_path, version)
            staged.append((full_path, updated))

    for full_path, updated in staged:
        with full_path.open("w", encoding="utf-8", newline="") as f:
            f.write(updated)


def _assert_file_versions(root: pathlib.Path, version: str, build_number: str) -> None:
    def read_text(rel_path: str) -> str:
        with (root / rel_path).open("r", encoding="utf-8", newline="") as f:
            return f.read()

    # Cargo.toml, libs/portable/Cargo.toml & server/Cargo.toml
    for rel_path in ("Cargo.toml", "libs/portable/Cargo.toml", "server/Cargo.toml"):
        text = read_text(rel_path)
        expected = f'version = "{version}"'
        if expected not in text.splitlines()[:10]:
            raise AssertionError(f"{rel_path} does not contain {expected!r} in [package]")

    # Cargo.lock
    cargo_lock = read_text("Cargo.lock")
    for pkg in ("rustdesk", "rustdesk-portable-packer"):
        pattern = re.compile(
            rf'\[\[package\]\]\r?\nname = "{re.escape(pkg)}"\r?\nversion = "{re.escape(version)}"\r?$'
            ,
            re.MULTILINE,
        )
        if len(pattern.findall(cargo_lock)) != 1:
            raise AssertionError(
                f"Cargo.lock missing exact package {pkg!r} version {version!r}"
            )
    # Confirm an unrelated crate in Cargo.lock was not touched.
    if 'name = "rustfft"' in cargo_lock and not re.search(
        r'\[\[package\]\]\r?\nname = "rustfft"\r?\nversion = "6\.2\.0"\r?$',
        cargo_lock,
        re.MULTILINE,
    ):
        raise AssertionError("Cargo.lock unrelated package rustfft was altered")

    # libs/portable/Cargo.lock
    portable_lock = read_text("libs/portable/Cargo.lock")
    portable_pat = re.compile(
        rf'\[\[package\]\]\r?\nname = "rustdesk-portable-packer"\r?\nversion = "{re.escape(version)}"\r?$',
        re.MULTILINE,
    )
    if len(portable_pat.findall(portable_lock)) != 1:
        raise AssertionError(
            f"libs/portable/Cargo.lock missing exact version {version!r}"
        )

    # server/Cargo.lock
    server_lock = read_text("server/Cargo.lock")
    server_pat = re.compile(
        rf'\[\[package\]\]\r?\nname = "rustdeskx-server"\r?\nversion = "{re.escape(version)}"\r?$',
        re.MULTILINE,
    )
    if len(server_pat.findall(server_lock)) != 1:
        raise AssertionError(
            f"server/Cargo.lock missing exact version {version!r}"
        )

    # Optional generated version.rs files (present in built trees, absent in clean checkouts)
    for rel_path in OPTIONAL_VERSION_RS_FILES:
        if (root / rel_path).is_file():
            ver_rs = read_text(rel_path)
            expected_const = f'pub const VERSION: &str = "{version}";'
            if expected_const not in ver_rs.splitlines():
                raise AssertionError(f"{rel_path} missing {expected_const!r}")

    # flutter/pubspec.yaml
    pubspec = read_text("flutter/pubspec.yaml")
    if f"version: {version}+{build_number}" not in pubspec.splitlines():
        raise AssertionError(
            f"flutter/pubspec.yaml missing version: {version}+{build_number}"
        )
    # Ensure Flutter 3.44 patch anchors remain intact.
    if "extended_text: 14.0.0" not in pubspec or "google_fonts: ^6.2.1" not in pubspec:
        raise AssertionError("flutter/pubspec.yaml Flutter 3.44 anchors were altered")

    # RPM specs
    for rel_path in (
        "res/rpm-flutter.spec",
        "res/rpm-flutter-suse.spec",
    ):
        spec = read_text(rel_path)
        if f"Version:    {version}" not in spec.splitlines():
            raise AssertionError(f"{rel_path} missing 'Version:    {version}'")

    # PKGBUILD
    pkgbuild = read_text("res/PKGBUILD")
    if f"pkgver={version}" not in pkgbuild.splitlines():
        raise AssertionError(f"res/PKGBUILD missing 'pkgver={version}'")

    # AppImage recipes
    for rel_path in (
        "appimage/AppImageBuilder-x86_64.yml",
        "appimage/AppImageBuilder-aarch64.yml",
    ):
        yml = read_text(rel_path)
        lines = yml.splitlines()
        if "version: 1" not in lines[:5]:
            raise AssertionError(
                f"{rel_path} top-level recipe schema 'version: 1' was corrupted!"
            )
        if f"    version: {version}" not in lines:
            raise AssertionError(
                f"{rel_path} missing '    version: {version}' under app_info:"
            )


def run_self_test(source_root: pathlib.Path) -> None:
    script_path = pathlib.Path(__file__).resolve()

    # 1. Verify invalid inputs are rejected (both via validator and CLI exit code 1).
    bad_versions = ("v0.1.0", "0.0.0", "1.2", "1.2.3-rc1", "abc", "")
    for bad in bad_versions:
        proc = subprocess.run(
            [sys.executable, str(script_path), "--version", bad, "--validate-only"],
            capture_output=True,
            text=True,
            check=False,
        )
        if proc.returncode == 0:
            raise AssertionError(f"expected invalid version {bad!r} to be rejected")
        if bad == "0.0.0":
            if "version must not be 0.0.0" not in proc.stderr:
                raise AssertionError(
                    f"unexpected stderr for {bad!r}: {proc.stderr!r}"
                )
        elif "version must look like 0.1.0 and must not include leading v" not in proc.stderr:
            raise AssertionError(f"unexpected stderr for {bad!r}: {proc.stderr!r}")

    bad_build_numbers = ("0", "abc", "-1", "01", "")
    for bad_bn in bad_build_numbers:
        proc = subprocess.run(
            [
                sys.executable,
                str(script_path),
                "--version",
                "0.1.0",
                "--build-number",
                bad_bn,
                "--validate-only",
            ],
            capture_output=True,
            text=True,
            check=False,
        )
        if proc.returncode == 0:
            raise AssertionError(
                f"expected invalid build-number {bad_bn!r} to be rejected"
            )

    valid_proc = subprocess.run(
        [
            sys.executable,
            str(script_path),
            "--version",
            "0.1.0",
            "--build-number",
            "1",
            "--validate-only",
        ],
        capture_output=True,
        text=True,
        check=False,
    )
    if valid_proc.returncode != 0:
        raise AssertionError(
            f"expected valid --validate-only to succeed: {valid_proc.stderr}"
        )

    # 2. Copy target files + patches + Flutter patch inputs into a temp directory.
    with tempfile.TemporaryDirectory(prefix="rustdeskx-set-version-test-") as tmp:
        tmp_root = pathlib.Path(tmp)
        for rel_path in (*TARGET_FILES, *SELF_TEST_EXTRA_FILES):
            src = source_root / rel_path
            dst = tmp_root / rel_path
            dst.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(src, dst)

        patches_src = source_root / ".github/patches"
        patches_dst = tmp_root / ".github/patches"
        shutil.copytree(patches_src, patches_dst)

        # 3. Verify rewriting to 0.0.1, 0.2.5, and 2.1.0 (with build-number 42).
        for version, build_number in (
            ("0.0.1", "42"),
            ("0.2.5", "42"),
            ("2.1.0", "42"),
        ):
            proc = subprocess.run(
                [
                    sys.executable,
                    str(script_path),
                    "--root",
                    str(tmp_root),
                    "--version",
                    version,
                    "--build-number",
                    build_number,
                ],
                capture_output=True,
                text=True,
                check=False,
            )
            if proc.returncode != 0:
                raise AssertionError(
                    f"rewrite to {version}+{build_number} failed: {proc.stderr}"
                )
            _assert_file_versions(tmp_root, version, build_number)

        # 3b. Verify optional generated version.rs files are updated when present.
        for rel_path in OPTIONAL_VERSION_RS_FILES:
            ver_path = tmp_root / rel_path
            ver_path.parent.mkdir(parents=True, exist_ok=True)
            ver_path.write_text(
                'pub const VERSION: &str = "0.1.0";\n'
                '#[allow(dead_code)]\n'
                'pub const BUILD_DATE: &str = "2026-01-01 00:00";\n',
                encoding="utf-8",
            )
        apply_version(tmp_root, "0.0.1", "42")
        _assert_file_versions(tmp_root, "0.0.1", "42")

        # 4. Verify CRLF preservation (important for Windows GitHub runners).
        crlf_root = tmp_root / "_crlf_check"
        for rel_path in TARGET_FILES:
            src = source_root / rel_path
            dst = crlf_root / rel_path
            dst.parent.mkdir(parents=True, exist_ok=True)
            raw = src.read_bytes().replace(b"\r\n", b"\n").replace(b"\n", b"\r\n")
            dst.write_bytes(raw)

        apply_version(crlf_root, "0.2.5", "42")
        _assert_file_versions(crlf_root, "0.2.5", "42")
        for rel_path in TARGET_FILES:
            data = (crlf_root / rel_path).read_bytes()
            if b"\r\n" not in data:
                raise AssertionError(f"CRLF lost in {rel_path}")
            if b"\n" in data.replace(b"\r\n", b""):
                raise AssertionError(f"Bare LF introduced in CRLF file {rel_path}")

        # 5. Verify Flutter lockfile patches still apply cleanly via git apply --check.
        subprocess.run(
            ["git", "init", "-q"],
            cwd=tmp_root,
            check=True,
            capture_output=True,
            text=True,
        )
        # Normalize pubspec.lock to LF in temp dir, matching CI patch script behavior.
        lock_file = tmp_root / "flutter/pubspec.lock"
        lock_file.write_bytes(lock_file.read_bytes().replace(b"\r\n", b"\n"))

        for patch_rel in (
            ".github/patches/flutter_3.22_bridge_pubspec.lock.diff",
            ".github/patches/flutter_3.44_pubspec.lock.diff",
        ):
            patch_bytes = (tmp_root / patch_rel).read_bytes().replace(b"\r\n", b"\n")
            proc = subprocess.run(
                ["git", "apply", "--check", "-"],
                cwd=tmp_root,
                input=patch_bytes,
                capture_output=True,
                check=False,
            )
            if proc.returncode != 0:
                raise AssertionError(
                    f"git apply --check failed for {patch_rel}: "
                    f"{proc.stderr.decode('utf-8', errors='replace')}"
                )

    print("set-version.py self-test passed.")


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Validate and apply RustDeskX version across repository manifests."
    )
    parser.add_argument(
        "--version",
        help="Release version in X.Y.Z format without leading v (e.g. 0.1.0)",
    )
    parser.add_argument(
        "--build-number",
        default="1",
        help="Positive integer Flutter/Android/iOS build number (default: 1)",
    )
    parser.add_argument(
        "--root",
        type=pathlib.Path,
        default=default_repo_root(),
        help="Repository root directory (default: two levels above this script)",
    )
    parser.add_argument(
        "--validate-only",
        action="store_true",
        help="Only validate --version and --build-number without modifying files",
    )
    parser.add_argument(
        "--self-test",
        action="store_true",
        help="Run self-tests in a temporary directory without modifying the repo",
    )
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(sys.argv[1:] if argv is None else argv)

    try:
        if args.self_test:
            run_self_test(args.root.resolve())
            return 0

        validate_inputs(args.version, args.build_number)
        if args.validate_only:
            return 0

        assert args.version is not None
        apply_version(args.root.resolve(), args.version, args.build_number)
        return 0
    except (ValueError, FileNotFoundError, RuntimeError, AssertionError, subprocess.CalledProcessError) as exc:
        print(str(exc), file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
