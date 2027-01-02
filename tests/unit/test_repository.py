"""Files of the app that must fit together."""

import json
import re

import pytest
import yaml
from ambientika import VERSION
from ambientika.core import DEFAULTS
from conftest import ROOT

APP = ROOT / "ambientika_server"
CONFIG = yaml.safe_load((APP / "config.yaml").read_text("utf-8"))
DOCKERFILE = (APP / "Dockerfile").read_text("utf-8")


def test_one_version_everywhere():
    assert CONFIG["version"] == VERSION
    assert f'io.hass.version="{VERSION}"' in DOCKERFILE
    assert f"\n## {VERSION}\n" in (APP / "CHANGELOG.md").read_text("utf-8")


def test_every_architecture_of_home_assistant():
    assert CONFIG["arch"] == ["aarch64", "amd64"] and 'io.hass.arch="aarch64|amd64"' in DOCKERFILE


def test_ports_of_the_units_and_of_the_dns_server():
    assert CONFIG["ports"] == {"11000/tcp": 11000, "53/udp": 53, "53/tcp": 53} | {f"{port}/udp": port for port in range(45000, 45016)}


def test_every_option_is_known_and_translated():
    assert set(CONFIG["schema"]) <= set(DEFAULTS) and len(CONFIG["schema"]) > 8
    for language in ("de", "en"):
        texts = yaml.safe_load((APP / f"translations/{language}.yaml").read_text("utf-8"))
        assert set(texts["configuration"]) == set(CONFIG["schema"])


def test_web_page_uses_relative_addresses_only():
    """Ingress serves the page below a path of its own."""
    page = (APP / "app/web/index.html").read_text("utf-8")
    assert not re.search(r"""(fetch\(['"`]/|(src|href)=['"]/|https?://)""", page)


def test_requirements_are_pinned():
    lines = (APP / "requirements.txt").read_text("utf-8").split()
    assert lines and all("==" in line for line in lines)


@pytest.mark.parametrize("name", ["known_frames.json"])
def test_fixtures(name):
    assert json.loads((ROOT / "tests/fixtures" / name).read_text("utf-8"))["frames"]
