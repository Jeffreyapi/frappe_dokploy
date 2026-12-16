"""`UNINSTALL_APPS` : désinstallation pilotée par Quai, exécutée par site-manager.

Ces tests exécutent réellement `site.sh` avec un faux `bench` à état (fichier JSON des apps
installées), plutôt que de lire le script comme du texte."""

import json
import os
import shutil
import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[1]
SITE_SH = ROOT / "deploy/scripts/site.sh"

FAKE_BENCH = r"""#!/usr/bin/env python3
import json, os, sys
state = os.environ["FAKE_STATE"]
with open(os.environ["FAKE_LOG"], "a") as log:
    log.write(" ".join(sys.argv[1:]) + "\n")
site, command, *rest = sys.argv[2], sys.argv[3], *sys.argv[4:]
apps = json.load(open(state))
if command == "list-apps":
    if os.environ.get("FAKE_LIST_FAILS"):
        sys.exit(1)
    print(json.dumps({site: apps}))
elif command == "uninstall-app":
    name = rest[0]
    if name == os.environ.get("FAKE_FAIL_ON"):
        sys.exit(1)
    if not os.environ.get("FAKE_UNINSTALL_NOOP"):
        json.dump([a for a in apps if a != name], open(state, "w"))
elif command == "install-app":
    json.dump(apps + [rest[0]], open(state, "w"))
else:
    sys.exit(0)
"""


class Site:
    def __init__(self, tmp: Path, installed: list[str]) -> None:
        self.tmp = tmp
        self.scripts = tmp / "scripts"
        self.scripts.mkdir()
        shutil.copy(SITE_SH, self.scripts / "site.sh")
        (self.scripts / "apply_config.py").write_text("")
        bin_dir = tmp / "bin"
        bin_dir.mkdir()
        bench = bin_dir / "bench"
        bench.write_text(FAKE_BENCH)
        bench.chmod(0o755)
        self.state = tmp / "apps.json"
        self.state.write_text(json.dumps(installed))
        self.log = tmp / "bench.log"
        self.log.write_text("")
        self.manifest = tmp / "manifest.json"
        self.manifest.write_text("[]")
        self.env = {
            **os.environ,
            "PATH": f"{bin_dir}:{os.environ['PATH']}",
            "FAKE_STATE": str(self.state),
            "FAKE_LOG": str(self.log),
            "SITE_NAME": "acme.example.com",
            "APPS_MANIFEST": str(self.manifest),
        }

    def run(self, function: str, **env: str) -> subprocess.CompletedProcess[str]:
        script = f'set -Eeuo pipefail; source "{self.scripts}/site.sh"; {function}'
        return subprocess.run(
            ["bash", "-c", script],
            env={**self.env, **env},
            capture_output=True,
            text=True,
            cwd=self.tmp,
        )

    @property
    def installed(self) -> list[str]:
        return json.loads(self.state.read_text())

    @property
    def commands(self) -> list[str]:
        return [line for line in self.log.read_text().splitlines() if " list-apps" not in line]


@pytest.fixture
def site(tmp_path: Path) -> Site:
    return Site(tmp_path, ["frappe", "erpnext", "hrms"])


def test_apps_are_uninstalled_in_the_order_received_without_a_local_backup(site: Site) -> None:
    result = site.run("uninstall_apps", UNINSTALL_APPS="hrms,erpnext")

    assert result.returncode == 0, result.stderr
    assert site.installed == ["frappe"]
    assert site.commands == [
        "--site acme.example.com uninstall-app hrms --yes --no-backup",
        "--site acme.example.com uninstall-app erpnext --yes --no-backup",
    ]


def test_without_the_variable_nothing_runs(site: Site) -> None:
    result = site.run("uninstall_apps", UNINSTALL_APPS="")

    assert result.returncode == 0 and site.commands == [] and site.installed[1:] == ["erpnext", "hrms"]


def test_an_app_already_absent_is_skipped_so_a_partial_failure_can_be_replayed(site: Site) -> None:
    site.state.write_text(json.dumps(["frappe", "erpnext"]))

    result = site.run("uninstall_apps", UNINSTALL_APPS="hrms,erpnext")

    assert result.returncode == 0, result.stderr
    assert "hrms is not installed" in result.stderr
    assert site.commands == ["--site acme.example.com uninstall-app erpnext --yes --no-backup"]


def test_the_first_failure_stops_everything_and_leaves_the_next_apps_alone(site: Site) -> None:
    result = site.run("uninstall_apps", UNINSTALL_APPS="hrms,erpnext", FAKE_FAIL_ON="hrms")

    assert result.returncode != 0
    assert site.installed == ["frappe", "erpnext", "hrms"]
    assert not any("erpnext --yes" in command for command in site.commands)


def test_an_uninstall_that_did_nothing_is_not_reported_as_a_success(site: Site) -> None:
    result = site.run("uninstall_apps", UNINSTALL_APPS="hrms", FAKE_UNINSTALL_NOOP="1")

    assert result.returncode != 0 and "still installed" in result.stderr


def test_an_unreadable_app_list_is_never_taken_for_an_absent_app(site: Site) -> None:
    result = site.run("uninstall_apps", UNINSTALL_APPS="hrms", FAKE_LIST_FAILS="1")

    assert result.returncode != 0 and "Cannot list the apps" in result.stderr
    assert site.commands == []


@pytest.mark.parametrize("value", ["Hrms", "hrms;rm", "hrms,,erpnext", "frappe", "1app", "hrms erpnext"])
def test_invalid_names_and_frappe_are_refused_before_any_bench_command(site: Site, value: str) -> None:
    result = site.run("uninstall_apps", UNINSTALL_APPS=value)

    assert result.returncode != 0
    assert site.commands == [] and site.installed == ["frappe", "erpnext", "hrms"]


def test_a_removed_app_is_never_reinstalled_by_the_same_run(site: Site) -> None:
    site.state.write_text(json.dumps(["frappe", "erpnext"]))

    result = site.run("install_apps", APPS="erpnext,hrms", UNINSTALL_APPS="hrms")

    assert result.returncode == 0, result.stderr
    assert not any("install-app" in command for command in site.commands)


def test_removing_the_last_app_does_not_fall_back_to_the_image_manifest(site: Site) -> None:
    """`APPS` vide = « toutes les apps du manifeste » : sans garde, l'app qu'on vient de
    désinstaller serait réinstallée dans le même passage."""
    site.state.write_text(json.dumps(["frappe"]))
    site.manifest.write_text(json.dumps([{"name": "hrms"}]))

    result = site.run("install_apps", APPS="", UNINSTALL_APPS="hrms")

    assert result.returncode == 0, result.stderr
    assert "Frappe only" in result.stderr
    assert site.installed == ["frappe"]


def test_other_apps_are_still_installed_normally(site: Site) -> None:
    site.state.write_text(json.dumps(["frappe"]))

    result = site.run("install_apps", APPS="erpnext,hrms", UNINSTALL_APPS="hrms")

    assert result.returncode == 0, result.stderr
    assert site.installed == ["frappe", "erpnext"]


@pytest.mark.parametrize("action", ["create", "restore"])
def test_uninstalling_is_refused_outside_an_update(site: Site, action: str) -> None:
    result = subprocess.run(
        ["bash", str(site.scripts / "site.sh"), action],
        env={
            **site.env,
            "UNINSTALL_APPS": "hrms",
            "DEPLOYMENT_ID": "d",
            "DB_ROOT_PASSWORD": "x",
            "ADMIN_PASSWORD": "x",
        },
        capture_output=True,
        text=True,
        cwd=site.tmp,
    )

    assert result.returncode != 0 and "only supported by the update action" in result.stderr
    assert site.commands == []


def _case(text: str, name: str) -> str:
    start = text.index(f"    {name})\n")
    return text[start : text.index("      ;;", start)]


def test_the_update_uninstalls_in_maintenance_before_installing_and_migrating() -> None:
    update = _case(SITE_SH.read_text(), "update")

    assert (
        update.index("enable_maintenance")
        < update.index("trap migration_failed ERR")
        < update.index("uninstall_apps")
        < update.index("install_apps")
        < update.index("migrate_site")
    )
    assert "uninstall_apps" not in _case(SITE_SH.read_text(), "create")
    assert "uninstall_apps" not in _case(SITE_SH.read_text(), "restore")


def test_site_manager_receives_the_variable() -> None:
    compose = (ROOT / "docker-compose.yml").read_text()
    manager = compose[compose.index("  site-manager:") : compose.index("  # ── Services applicatifs")]

    assert "UNINSTALL_APPS:       ${UNINSTALL_APPS:-}" in manager
