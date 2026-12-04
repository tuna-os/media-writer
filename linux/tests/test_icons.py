"""Every symbolic icon that the app names exists in the icon theme of the
runtime. A missing name draws a broken-image glyph: GNOME 51's Adwaita has
no emblem-ok-symbolic, and the "Compatible" verdict and both done pages
showed that glyph (found by the gui-migrate cell of linux.yml).

CI runs this inside the Flatpak, where /usr/share/icons is the GNOME
runtime's. Outside it, the test checks the theme of the host when it has one.
"""

import os
import re

import pytest

import tunaos_media_writer

THEME = "/usr/share/icons/Adwaita"
_ICON = re.compile(r'"([a-z0-9-]+-symbolic)"')


def icon_names() -> set[str]:
    package = os.path.dirname(tunaos_media_writer.__file__)
    names = set()
    for entry in os.listdir(package):
        if entry.endswith(".py"):
            with open(os.path.join(package, entry), encoding="utf-8") as fh:
                names.update(_ICON.findall(fh.read()))
    return names


def theme_icons() -> set[str]:
    found = set()
    for _root, _dirs, files in os.walk(THEME):
        found.update(name.rsplit(".", 1)[0] for name in files)
    return found


@pytest.mark.skipif(not os.path.isdir(THEME), reason="no Adwaita icon theme here")
def test_every_icon_exists_in_the_theme():
    names = icon_names()
    assert names, "no icon names found in the app"
    missing = sorted(names - theme_icons())
    assert not missing, f"not in {THEME}: {missing}"
