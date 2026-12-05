import pytest

from tunaos_media_writer import helper


@pytest.fixture
def no_helper_on_disk(monkeypatch):
    """Neither /app/bin nor $PATH offers an executable helper."""
    monkeypatch.delenv(helper.HELPER_ENV, raising=False)
    monkeypatch.setattr(helper.shutil, "which", lambda _name: None)
    monkeypatch.setattr(helper.os, "access", lambda _path, _mode: False)


def test_env_override_wins_without_being_checked(monkeypatch):
    monkeypatch.setenv(helper.HELPER_ENV, "/somewhere/else/helper")
    monkeypatch.setattr(helper.os, "access", lambda _path, _mode: False)
    assert helper.find_helper() == "/somewhere/else/helper"


def test_empty_override_is_ignored(monkeypatch, no_helper_on_disk):
    monkeypatch.setenv(helper.HELPER_ENV, "")
    with pytest.raises(helper.HelperMissing):
        helper.find_helper()


def test_bundled_helper_is_preferred_over_path(monkeypatch, no_helper_on_disk):
    monkeypatch.setattr(helper.shutil, "which", lambda _name: "/usr/bin/" + helper.HELPER_NAME)
    monkeypatch.setattr(helper.os, "access", lambda _path, _mode: True)
    assert helper.find_helper() == "/app/bin/" + helper.HELPER_NAME


def test_path_helper_is_used_when_not_bundled(monkeypatch, no_helper_on_disk):
    on_path = "/usr/bin/" + helper.HELPER_NAME
    monkeypatch.setattr(helper.shutil, "which", lambda _name: on_path)
    monkeypatch.setattr(helper.os, "access", lambda path, _mode: path == on_path)
    assert helper.find_helper() == on_path


def test_missing_helper_names_the_binary(no_helper_on_disk):
    with pytest.raises(helper.HelperMissing, match=helper.HELPER_NAME):
        helper.find_helper()
