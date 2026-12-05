"""Guardrails for the manual signed-upload workflow.

The workflow signs with an App Store Connect API key held in a protected GitHub
Environment. The repository is public, so what keeps the key safe is the shape of
the workflow: it can start only by hand, it needs a reviewer's approval, it never
reads secrets outside its own steps, and it never writes a secret to a log or an
artifact.
"""

import json
import re
import subprocess
from pathlib import Path
from typing import cast

import yaml

WORKFLOW = Path(".github/workflows/signed-beta.yml")
SECRET_NAMES = (
    "ASC_KEY_P8",
    "ASC_KEY_ID",
    "ASC_ISSUER_ID",
    "APPLE_TEAM_ID",
    "BUNDLE_ID",
    "SIGNING_CERT_P12_BASE64",
    "SIGNING_CERT_PASSWORD",
)
PINNED_ACTION = re.compile(r"^\s*uses:\s*[^#\s]+@(?P<sha>[0-9a-f]{40})(?:\s+#.*)?$")


def _load() -> dict[str, object]:
    raw = cast("dict[object, object]", yaml.safe_load(WORKFLOW.read_text()))
    # YAML 1.1 reads the bare key `on` as True; give it its real name.
    return {("on" if key is True else str(key)): value for key, value in raw.items()}


def _jobs() -> dict[str, dict[str, object]]:
    return cast("dict[str, dict[str, object]]", _load()["jobs"])


def _steps() -> list[dict[str, object]]:
    (job,) = _jobs().values()
    return cast("list[dict[str, object]]", job["steps"])


def test_it_starts_only_by_hand() -> None:
    triggers = _load()["on"]
    assert isinstance(triggers, dict)
    assert set(cast("dict[str, object]", triggers)) == {"workflow_dispatch"}


def test_it_runs_in_the_protected_environment_with_read_only_permissions() -> None:
    (job,) = _jobs().values()
    assert job["environment"] == "testflight"
    assert _load()["permissions"] == {"contents": "read"}
    assert "permissions" not in job or job["permissions"] == {"contents": "read"}


def test_it_runs_on_a_hosted_macos_runner_and_pins_every_action() -> None:
    (job,) = _jobs().values()
    assert str(job["runs-on"]).startswith("macos-")
    text = WORKFLOW.read_text()
    uses_lines = [line for line in text.splitlines() if "uses:" in line]
    assert uses_lines
    assert all(PINNED_ACTION.match(line) for line in uses_lines)
    checkout = next(s for s in _steps() if "actions/checkout" in str(s.get("uses")))
    assert cast("dict[str, object]", checkout["with"])["persist-credentials"] is False


def test_secrets_are_read_only_through_step_environments() -> None:
    text = WORKFLOW.read_text()
    for name in SECRET_NAMES:
        assert f"secrets.{name}" in text
        for line in text.splitlines():
            if f"secrets.{name}" in line:
                assert re.match(
                    rf"^\s+{name}: \$\{{\{{ secrets\.{name} \}}\}}\s*$", line
                )
    for step in _steps():
        run = str(step.get("run", ""))
        assert "secrets." not in run
        references = cast("list[str]", re.findall(r"\$\{\{(.*?)\}\}", run))
        assert all(reference.strip().startswith("github.") for reference in references)


def test_no_step_prints_or_uploads_a_secret() -> None:
    text = WORKFLOW.read_text()
    assert "set -x" not in text
    assert "actions/upload-artifact" not in text
    for line in text.splitlines():
        stripped = line.strip()
        if stripped.startswith(("echo ", "printf ", "cat ")) and "$ASC_KEY_P8" in line:
            assert ">" in line  # only ever redirected into the key file
    # Registering a derived value for masking is the one allowed echo.
    printed = "\n".join(
        line for line in text.splitlines() if "::add-mask::" not in line
    )
    for name in SECRET_NAMES:
        assert not re.search(
            rf"echo[^\n]*\$\{{?{name}\}}?(?!\w)[^\n>|]*$", printed, re.MULTILINE
        )


def test_the_key_file_is_private_and_always_removed() -> None:
    steps = _steps()
    write_step = next(s for s in steps if "ASC_KEY_P8" in str(s.get("env", {})))
    run = str(write_step["run"])
    assert "umask 077" in run
    cleanup = steps[-1]
    assert cleanup.get("if") == "${{ always() }}"
    assert "rm -f" in str(cleanup["run"])


def test_it_checks_the_secret_formats_without_printing_them() -> None:
    check = next(s for s in _steps() if "Check the signing secrets" in str(s["name"]))
    run = str(check["run"])
    assert "BEGIN PRIVATE KEY" in run
    assert "{10}" in run  # Team ID and Key ID are ten characters
    assert "[0-9a-fA-F]{8}-" in run  # the Issuer ID is a UUID
    assert "echo" not in run.replace('echo "::error::', "").replace(
        'echo "::add-mask::', ""
    )
    assert 'echo "::add-mask::iCloud.$BUNDLE_ID"' in run


def test_the_dispatch_inputs_are_validated_before_they_reach_the_build() -> None:
    check = next(s for s in _steps() if "Check the signing secrets" in str(s["name"]))
    env = cast("dict[str, str]", check["env"])
    assert env["BUNDLE_ID"] == "${{ secrets.BUNDLE_ID }}"
    assert env["MARKETING_VERSION"] == "${{ inputs.marketing_version }}"
    run = str(check["run"])
    assert r"^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$" in run
    assert r"^[0-9]+(\.[0-9]+){0,2}$" in run


def test_it_signs_with_the_api_key_and_uploads_directly() -> None:
    text = WORKFLOW.read_text()
    for needle in (
        "xcodebuild archive",
        "-allowProvisioningUpdates",
        "-authenticationKeyPath",
        "-authenticationKeyID",
        "-authenticationKeyIssuerID",
        "-exportArchive",
        "<key>destination</key>",
        "<string>upload</string>",
        "<key>method</key>",
        "app-store-connect",
        "CURRENT_PROJECT_VERSION=$BUILD_NUMBER",
        "BUILD_NUMBER=$((GITHUB_RUN_NUMBER + 100))",
    ):
        assert needle in text
    assert "CODE_SIGNING_ALLOWED=NO" not in text


def test_the_bundle_id_is_a_secret_not_an_input_and_no_identity_is_in_the_file() -> (
    None
):
    text = WORKFLOW.read_text()
    inputs = cast(
        "dict[str, object]",
        cast("dict[str, object]", _load()["on"])["workflow_dispatch"],
    )
    assert set(cast("dict[str, object]", inputs["inputs"])) == {
        "marketing_version",
        "configuration",
    }
    assert "inputs.bundle_id" not in text
    assert "com.mwdearing" not in text
    assert not re.search(
        r"\b[A-Z0-9]{10}\b(?<![A-Z]{10})", re.sub(r"[A-Z_]{3,}", "", text)
    )


def test_it_runs_only_from_main() -> None:
    (job,) = _jobs().values()
    condition = str(job["if"])
    assert "github.ref == 'refs/heads/main'" in condition
    assert "github.event_name == 'workflow_dispatch'" in condition


def test_xcodebuild_output_stays_out_of_the_public_log() -> None:
    text = WORKFLOW.read_text()
    assert 'quiet Archive "$RUNNER_TEMP/archive.log" xcodebuild archive' in text
    assert 'quiet Export "$RUNNER_TEMP/export.log" xcodebuild -exportArchive' in text
    # The build log file is searched and never printed.
    assert "$log" in text
    for line in text.splitlines():
        stripped = line.strip()
        if "$log" in stripped and not stripped.startswith(
            ("local ", "if ", "grep -q", "errs=$(grep ", "codes=$(grep -oE ")
        ):
            assert (
                stripped.startswith(("quiet ", '"$RUNNER_TEMP'))
                or '> "$log"' in stripped
            )
    assert "tail " not in text
    assert "sed -E" not in text
    assert "category:" in text
    # Only fixed Apple code patterns are printed from the log; never raw lines.
    assert "ITMS-[0-9]{5,6}" in text
    assert "xcodebuild: $line" not in text
    assert "xcodebuild reports a distribution" in text
    cleanup = _steps()[-1]
    assert "archive.log" in str(cleanup["run"])
    assert "export.log" in str(cleanup["run"])


def test_the_default_marketing_version_is_the_recorded_one() -> None:
    text = WORKFLOW.read_text()
    assert "component-versions.json" in text
    assert "ios_companion" in text
    assert "1.2.$GITHUB_RUN_NUMBER" not in text


IMPORT_STEP = "Import the stored signing certificate into a temporary keychain"


def _import_step() -> dict[str, object]:
    return next(s for s in _steps() if str(s.get("name")) == IMPORT_STEP)


def test_the_stored_certificate_is_imported_before_the_archive() -> None:
    # A fresh runner has no signing identity, so automatic signing would create a
    # new development certificate on every run until the team reaches Apple's
    # limit. One stored certificate, imported into a keychain that lives only for
    # the run, is reused instead.
    names = [str(step.get("name", "")) for step in _steps()]
    assert names.index(
        "Check the signing secrets and write the key file"
    ) < names.index(IMPORT_STEP)
    assert names.index(IMPORT_STEP) < names.index("Archive with automatic signing")
    step = _import_step()
    assert set(cast("dict[str, str]", step["env"])) == {
        "SIGNING_CERT_P12_BASE64",
        "SIGNING_CERT_PASSWORD",
        "APPLE_TEAM_ID",
    }
    run = str(step["run"])
    assert "umask 077" in run
    assert "security create-keychain" in run
    assert "security import" in run
    assert "security set-key-partition-list" in run
    assert "security list-keychains -d user -s" in run
    assert "find-identity -v -p codesigning" in run


def test_the_keychain_password_is_made_per_run_and_is_not_a_secret() -> None:
    run = str(_import_step()["run"])
    assert "KEYCHAIN_PASSWORD=$(openssl rand -hex" in run
    assert "secrets.KEYCHAIN_PASSWORD" not in WORKFLOW.read_text()


def test_the_import_never_prints_the_certificate_or_its_password() -> None:
    run = str(_import_step()["run"])
    assert "echo" not in run.replace('echo "::error::', "")
    for line in run.splitlines():
        stripped = line.strip()
        if "SIGNING_CERT_P12_BASE64" in stripped and stripped.startswith("printf"):
            assert (
                "| base64 --decode >" in stripped
            )  # only ever decoded into the private file
        if stripped.startswith("security "):
            # Nothing a security command says reaches the public log.
            assert (
                "> /dev/null" in stripped or "| grep -q" in stripped or "$(" in stripped
            )


def test_the_temporary_keychain_and_certificate_file_are_always_removed() -> None:
    cleanup = _steps()[-1]
    assert cleanup.get("if") == "${{ always() }}"
    run = str(cleanup["run"])
    assert "security delete-keychain" in run
    assert "signing.keychain-db" in run
    assert "signing.p12" in run
    assert "AuthKey.p8" in run


def test_the_stored_certificate_must_belong_to_the_signing_team() -> None:
    # A valid development identity of another team would pass the identity check, and
    # Xcode would then create a new certificate for the right team on every run after
    # all. The certificate's organisational unit is the team it was issued to.
    run = str(_import_step()["run"])
    check = next(line for line in run.splitlines() if "find-certificate" in line)
    assert "openssl x509 -noout -subject" in check
    assert '"OU *= *$APPLE_TEAM_ID' in check
    assert "| grep -q" in check
    assert run.index("find-identity") < run.index("find-certificate")


def test_the_stored_bundle_is_rewrapped_in_the_form_the_keychain_reads() -> None:
    # A bundle written by OpenSSL 3 uses AES and a SHA-256 MAC, which the macOS keychain
    # import refuses with the same message as a wrong password. The step first proves
    # the password opens the bundle, then re-wraps it with the older algorithms. The
    # unwrapped copy is private, and removed whether or not the re-wrap worked.
    run = str(_import_step()["run"])
    lines = [line.strip() for line in run.splitlines()]
    check = next(line for line in lines if "pkcs12" in line and "-noout" in line)
    assert "-passin env:SIGNING_CERT_PASSWORD" in check
    assert "does not open" in check
    rewrap = next(line for line in lines if "pkcs12 -export" in line)
    for option in ("-keypbe PBE-SHA1-3DES", "-certpbe PBE-SHA1-3DES", "-macalg sha1"):
        assert option in rewrap
    assert "-passout env:SIGNING_CERT_PASSWORD" in rewrap
    assert run.index("umask 077") < run.index("signing.pem")
    after = lines[lines.index(rewrap) + 1 :]
    assert 'rm -f "$RUNNER_TEMP/signing.pem"' in after[0]  # on failure
    assert after[1] == 'rm -f "$RUNNER_TEMP/signing.pem"'  # on success
    assert run.index("pkcs12 -export") < run.index("security import")
    imported = next(line for line in lines if line.startswith("security import"))
    assert "signing-keychain.p12" in imported
    cleanup = str(_steps()[-1]["run"])
    assert "signing-keychain.p12" in cleanup
    assert "signing.pem" in cleanup


def test_the_build_configuration_is_a_fixed_choice_validated_before_the_archive() -> (
    None
):
    dispatch = cast(
        "dict[str, object]",
        cast("dict[str, object]", _load()["on"])["workflow_dispatch"],
    )
    inputs = cast("dict[str, dict[str, object]]", dispatch["inputs"])
    configuration = inputs["configuration"]
    assert configuration["type"] == "choice"
    assert configuration["options"] == ["Release", "AppStore"]
    assert configuration["default"] == "Release"
    archive = next(s for s in _steps() if "Archive" in str(s["name"]))
    env = cast("dict[str, str]", archive["env"])
    assert env["BUILD_CONFIGURATION"] == "${{ inputs.configuration }}"
    run = str(archive["run"])
    choice_check = (
        '[[ "$BUILD_CONFIGURATION" == "Release" || '
        '"$BUILD_CONFIGURATION" == "AppStore" ]]'
    )
    assert choice_check in run
    assert '-configuration "$BUILD_CONFIGURATION"' in run
    assert "-configuration Release" not in WORKFLOW.read_text()


# The xcodebuild command line and build settings are echoed at the top of every log.
INVOCATION_HEADER = """\
Command line invocation:
    /usr/bin/xcodebuild archive -project X.xcodeproj -allowProvisioningUpdates \
        -authenticationKeyPath /tmp/asc/AuthKey.p8 -authenticationKeyID KEYID00000 \
        DEVELOPMENT_TEAM=tid MARKETING_VERSION=1.2.2 CURRENT_PROJECT_VERSION=140

Build settings from command line:
    CODE_SIGN_STYLE = Automatic
    CURRENT_PROJECT_VERSION = 140
    DEVELOPMENT_TEAM = tid
    MARKETING_VERSION = 1.2.2
    PRODUCT_BUNDLE_IDENTIFIER = com.example.fixture

note: Using profile and certificate settings from the project
"""


def _quiet_source(step_name: str) -> str:
    step = next(s for s in _steps() if str(s["name"]) == step_name)
    run = str(step["run"])
    lines = run[run.index("quiet() {") :].splitlines()
    return "\n".join(lines[: lines.index("}") + 1])


def _categories(step_name: str, log_text: str, tmp_path: Path) -> list[str]:
    fixture = tmp_path / "fixture.log"
    _ = fixture.write_text(log_text)
    script = (
        "set -euo pipefail\n"
        f"{_quiet_source(step_name)}\n"
        f'quiet Probe "{tmp_path}/probe.log" bash -c \'cat "{fixture}"; exit 65\'\n'
    )
    result = subprocess.run(
        ["bash", "-c", script],
        capture_output=True,
        text=True,
        check=False,
    )
    assert result.returncode == 1
    return [
        line.split("category: ", 1)[1]
        for line in result.stdout.splitlines()
        if "category: " in line
    ]


STEPS_WITH_QUIET = (
    "Archive with automatic signing",
    "Export and upload to App Store Connect",
)


def test_a_compile_error_is_not_blamed_on_the_key_team_or_version(
    tmp_path: Path,
) -> None:
    log = (
        INVOCATION_HEADER
        + "/src/App/Foo.swift:12:5: error: cannot find 'bar' in scope\n"
        + "** ARCHIVE FAILED **\n"
    )
    for name in STEPS_WITH_QUIET:
        assert _categories(name, log, tmp_path) == ["a Swift compile error"]


def test_a_real_key_error_still_names_the_key_only(tmp_path: Path) -> None:
    log = (
        INVOCATION_HEADER
        + "error: exportArchive: Authentication credentials are missing or invalid.\n"
    )
    for name in STEPS_WITH_QUIET:
        assert _categories(name, log, tmp_path) == [
            "the App Store Connect key was rejected"
        ]


def test_a_missing_profile_names_the_profile_only(tmp_path: Path) -> None:
    log = (
        INVOCATION_HEADER + "error: No profiles for 'com.example.fixture' were found\n"
    )
    for name in STEPS_WITH_QUIET:
        assert _categories(name, log, tmp_path) == ["a provisioning profile problem"]


def test_a_failure_with_no_error_line_names_no_category(tmp_path: Path) -> None:
    for name in STEPS_WITH_QUIET:
        assert _categories(name, INVOCATION_HEADER, tmp_path) == []


def test_the_two_quiet_helpers_stay_identical() -> None:
    assert _quiet_source(STEPS_WITH_QUIET[0]) == _quiet_source(STEPS_WITH_QUIET[1])


VERIFY_STEP = "Verify the archive before upload"


def test_the_archive_is_read_back_between_the_archive_and_the_upload() -> None:
    names = [str(step.get("name", "")) for step in _steps()]
    assert (
        names.index("Archive with automatic signing")
        < names.index(VERIFY_STEP)
        < names.index("Export and upload to App Store Connect")
    )


def test_the_archive_check_covers_what_the_build_should_contain() -> None:
    step = next(s for s in _steps() if str(s["name"]) == VERIFY_STEP)
    env = cast("dict[str, str]", step["env"])
    assert env["BUNDLE_ID"] == "${{ secrets.BUNDLE_ID }}"
    assert env["BUILD_CONFIGURATION"] == "${{ inputs.configuration }}"
    run = str(step["run"])
    for needle in (
        "PlistBuddy",
        "CFBundleIdentifier",
        "CFBundleShortVersionString",
        "CFBundleVersion",
        "HealthBridgeSourceCommit",
        "$BUNDLE_ID",
        "$MARKETING_VERSION",
        "$BUILD_NUMBER",
        "$GITHUB_SHA",
        "codesign --verify --strict",
        "codesign -d --entitlements :-",
        "com.apple.developer.icloud-",
        "AppStore",
        "shasum -a 256",
        "Products/Applications",
    ):
        assert needle in run, needle
    # The values it compares are the ones the archive step stamped.
    archive = str(
        next(s for s in _steps() if str(s["name"]) == "Archive with automatic signing")[
            "run"
        ]
    )
    assert 'echo "MARKETING_VERSION=$MARKETING_VERSION" >> "$GITHUB_ENV"' in archive
    assert 'echo "BUILD_NUMBER=$BUILD_NUMBER" >> "$GITHUB_ENV"' in archive


def test_the_archive_check_prints_only_pass_or_fail_lines_and_the_checksum() -> None:
    step = next(s for s in _steps() if str(s["name"]) == VERIFY_STEP)
    run = str(step["run"])
    for line in run.splitlines():
        stripped = line.strip()
        if stripped.startswith("echo ") and "::add-mask::" not in stripped:
            assert re.match(r'^echo "(::error::|ok: )[^$`]*( \$SUM)?"$', stripped), (
                stripped
            )
    assert "set -x" not in run
    assert "cat " not in run


def test_both_ipa_workflows_default_to_the_recorded_marketing_version() -> None:
    build = Path(".github/workflows/build-ipa.yml").read_text()
    assert "1.2.$GITHUB_RUN_NUMBER" not in build
    assert "component-versions.json" in build
    assert "ios_companion" in build


def test_the_marketing_version_has_one_recorded_source_that_fork_md_names() -> None:
    recorded = cast(
        "dict[str, dict[str, str]]",
        json.loads(Path("component-versions.json").read_text()),
    )
    version = recorded["ios_companion"]["marketing_version"]
    pbxproj = Path(
        "ios/HealthBridgeCompanion/HealthBridgeCompanion.xcodeproj/project.pbxproj"
    ).read_text()
    assert set(re.findall(r"\bMARKETING_VERSION = ([^;]+);", pbxproj)) == {version}
    fork = Path("FORK.md").read_text()
    (rule,) = [line for line in fork.splitlines() if line.startswith("- Version:")]
    assert f"currently {version}" in rule
    assert "1.2.<run number>" not in rule
    assert "do not bump" not in rule


def test_the_docs_do_not_claim_which_release_is_latest() -> None:
    for name in (
        "README.md",
        "SECURITY.md",
        "docs/versioning.md",
        ".github/release/README.md",
    ):
        text = Path(name).read_text()
        assert "including the one marked Latest" not in text, name
        assert "including the one currently marked Latest" not in text, name
        assert "stays on the last app release" not in text, name
        assert "never marked Latest" not in text, name
    versioning = Path("docs/versioning.md").read_text()
    assert "--latest=false" in versioning
    assert "gh release view" in versioning


def test_the_archive_check_refuses_empty_values() -> None:
    """An unset secret and an unreadable plist key must not compare equal."""
    step = next(s for s in _steps() if str(s["name"]) == VERIFY_STEP)
    run = str(step["run"])
    assert '[[ -n "$2" && -n "$actual" && "$actual" == "$2" ]]' in run
    for key in (
        "CFBundleIdentifier",
        "CFBundleShortVersionString",
        "CFBundleVersion",
        "HealthBridgeSourceCommit",
    ):
        assert f"same {key} " in run, key


def test_failure_publishes_only_plain_word_error_lines() -> None:
    text = WORKFLOW.read_text()
    # Each failure branch prints a line only when it is plain words after "error: ".
    assert text.count("while IFS= read -r line; do") == 2
    assert text.count('msg="${line#*error: }"') == 2
    assert text.count("[A-Za-z][A-Za-z\\ ,\\'\\(\\)\\-]{5,160}$") == 2
    assert text.count('echo "::error::xcodebuild: $msg"') == 2
