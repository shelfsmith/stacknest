# SPDX-License-Identifier: MIT
import os
import sys
import unicodedata

import pytest

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))
import paths  # noqa: E402


def test_parse_roots_unset_or_empty():
    assert paths.parse_roots(None) == []
    assert paths.parse_roots("") == []


def test_parse_roots_resolves_each_root(tmp_path):
    real = tmp_path / "real"
    real.mkdir()
    link = tmp_path / "link"
    link.symlink_to(real)
    assert paths.parse_roots(f"{real}:{link}") == [os.path.realpath(real), os.path.realpath(real)]


def test_parse_roots_drops_relative_and_empty_entries(tmp_path, capsys):
    roots = paths.parse_roots(f"::relative/dir:{tmp_path}:")
    assert roots == [os.path.realpath(tmp_path)]
    err = capsys.readouterr().err
    assert "relative/dir" in err
    assert err.count("\n") == 4


def test_parse_roots_all_dropped_is_unset(capsys):
    assert paths.parse_roots("a:b/c:") == []


@pytest.fixture
def root(tmp_path):
    r = tmp_path / "comic"
    r.mkdir()
    return os.path.realpath(r)


def test_root_itself_is_allowed(root):
    assert paths.check_under_roots(root, [root]) == root


def test_file_under_root_is_allowed(root):
    target = os.path.join(root, "a", "b.cbz")
    assert paths.check_under_roots(target, [root]) == target


def test_file_under_second_root_is_allowed(root, tmp_path):
    other = os.path.realpath(tmp_path)
    assert paths.check_under_roots(os.path.join(other, "x"), [root, other]) == os.path.join(other, "x")


def test_sibling_with_same_prefix_is_refused(root, tmp_path):
    with pytest.raises(paths.PathNotAllowed):
        paths.check_under_roots(root + "2/x", [root])
    # Both folders exist, so the refusal comes from the boundary check alone.
    base = os.path.realpath(tmp_path)
    os.makedirs(os.path.join(base, "root", "x"))
    os.makedirs(os.path.join(base, "root2", "x"))
    with pytest.raises(paths.PathNotAllowed):
        paths.check_under_roots(os.path.join(base, "root2", "x"), [os.path.join(base, "root")])


def test_dotdot_leaving_root_is_refused(root):
    with pytest.raises(paths.PathNotAllowed) as e:
        paths.check_under_roots(os.path.join(root, "..", "x"), [root])
    assert str(e.value).startswith("Path is outside the allowed roots (STACKNEST_MCP_PATH_ROOTS): ")


def test_dotdot_staying_under_root_is_resolved(root):
    assert paths.check_under_roots(os.path.join(root, "a", "..", "b"), [root]) == os.path.join(root, "b")


def test_symlink_under_root_pointing_outside_is_refused(root, tmp_path):
    outside = tmp_path / "outside"
    outside.mkdir()
    os.symlink(outside, os.path.join(root, "link"))
    with pytest.raises(paths.PathNotAllowed):
        paths.check_under_roots(os.path.join(root, "link", "f.cbz"), [root])


def test_symlink_under_root_pointing_inside_returns_resolved_path(root):
    os.mkdir(os.path.join(root, "real"))
    os.symlink(os.path.join(root, "real"), os.path.join(root, "link"))
    got = paths.check_under_roots(os.path.join(root, "link", "f.cbz"), [root])
    assert got == os.path.join(root, "real", "f.cbz")


def test_relative_path_is_refused(root, monkeypatch):
    monkeypatch.chdir(root)
    with pytest.raises(paths.PathNotAllowed):
        paths.check_under_roots("x.cbz", [root])


def test_empty_path_is_refused(root):
    with pytest.raises(paths.PathNotAllowed):
        paths.check_under_roots("", [root])


def test_no_roots_refuses_everything(root):
    with pytest.raises(paths.PathNotAllowed):
        paths.check_under_roots(root, [])


def test_filesystem_root_allows_absolute_paths(root):
    assert paths.check_under_roots(os.path.join(root, "x"), ["/"]) == os.path.join(root, "x")


# --- Unicode forms of the same name ---

NFC_NAME = unicodedata.normalize("NFC", "\u30d6\u30c3\u30af")     # composed
NFD_NAME = unicodedata.normalize("NFD", NFC_NAME)                 # decomposed


@pytest.mark.parametrize("root_name, path_name", [(NFC_NAME, NFD_NAME), (NFD_NAME, NFC_NAME)])
def test_unicode_forms_of_a_root_are_the_same_folder(root, root_name, path_name):
    assert root_name != path_name
    allowed = os.path.join(root, root_name)
    for given in (os.path.join(root, path_name), os.path.join(root, path_name, path_name + ".cbz")):
        assert paths.check_under_roots(given, [allowed]) == given    # returned in its own spelling


def test_roots_keep_their_own_spelling(root):
    given = os.path.join(root, NFD_NAME)
    assert paths.parse_roots(given) == [given]


def test_unicode_comparison_keeps_the_folder_boundary(root):
    allowed = os.path.join(root, unicodedata.normalize("NFC", "\u30d5"))
    with pytest.raises(paths.PathNotAllowed):       # base letter + combining mark is another name
        paths.check_under_roots(os.path.join(root, NFD_NAME[:2], "a.cbz"), [allowed])


def test_letter_case_still_matters(root):
    with pytest.raises(paths.PathNotAllowed):
        paths.check_under_roots(os.path.join(root, "BOOKS", "a.cbz"), [os.path.join(root, "books")])
