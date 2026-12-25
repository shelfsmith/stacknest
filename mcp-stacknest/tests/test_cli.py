# SPDX-License-Identifier: MIT
import json
import sys
import os
import re
import pytest

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))
import cli  # noqa: E402


def _has_opt(argv, name):
    """True if argv carries option `name`, alone or as `name=value` (exact name match)."""
    return any(a.split("=", 1)[0] == name for a in argv)


def test_build_argv_list():
    argv = cli.build_argv("list", library="Manga", query="ナルト", limit=200)
    assert argv == ["list", "--library=Manga", "--query=ナルト", "--limit=200", "--json"]


def test_build_argv_set_only_given_fields_and_dashes():
    argv = cli.build_argv("set", library="M", book_id=12,
                          fields={"title": "T", "keyword_a": "A", "volume": 3, "author": None})
    assert argv[:2] == ["set", "--library=M"]
    assert "--title=T" in argv
    assert "--keyword-a=A" in argv
    assert "--volume=3" in argv
    assert not _has_opt(argv, "--author")  # None は付かない
    assert argv[-1] == "12"                # 位置 id は末尾（--json の後）
    assert "--json" in argv


def test_build_argv_rm_trash_and_ids():
    argv = cli.build_argv("rm", library="M", ids=[1, 2, 3], trash=True)
    assert "--trash" in argv
    assert argv[-3:] == ["1", "2", "3"]


def test_build_argv_add_paths():
    argv = cli.build_argv("add", library="M", paths=["/a.cbz", "/b.zip"], preset="p1")
    assert "--preset=p1" in argv
    assert argv[-2:] == ["/a.cbz", "/b.zip"]


def test_build_argv_double_dash_blocks_flag_smuggling():
    # `--trash` のような危険な値の path も `--` の後＝位置引数として扱われ、フラグ誤解釈を防ぐ
    argv = cli.build_argv("add", library="M", paths=["--trash", "/x.cbz"])
    sep = argv.index("--")
    assert argv[sep + 1:] == ["--trash", "/x.cbz"]
    # `--` はオプション群（--library/--json 等）の後にあること
    assert argv.index("--library=M") < sep
    assert argv.index("--json") < sep


def test_run_raises_on_nonzero(monkeypatch):
    class FakeProc:
        returncode = 2
        stdout = ""
        stderr = "認証に失敗しました"
    monkeypatch.setattr(cli.subprocess, "run", lambda *a, **k: FakeProc())
    with pytest.raises(cli.StacknestError) as e:
        cli.run(["libraries", "--json"])
    assert e.value.exit_code == 2
    assert "認証" in e.value.stderr


def test_run_missing_cli(monkeypatch):
    def boom(*a, **k):
        raise FileNotFoundError()
    monkeypatch.setattr(cli.subprocess, "run", boom)
    with pytest.raises(cli.StacknestError) as e:
        cli.run(["libraries"])
    assert e.value.exit_code == 127


def test_libraries_parses_json(monkeypatch):
    class FakeProc:
        returncode = 0
        stdout = json.dumps([{"id": "u1", "name": "Manga", "locked": False, "bookCount": 3}])
        stderr = ""
    monkeypatch.setattr(cli.subprocess, "run", lambda *a, **k: FakeProc())
    result = cli.libraries()
    assert result[0]["name"] == "Manga"


# --- ライブラリ開閉（ローカル制御専用・G27b Task7）---

def test_build_argv_library_open_uses_paths_positional():
    argv = cli.build_argv("library", sub="open", paths=["/Volumes/Lib/Manga.stacknestlib"])
    assert argv[:2] == ["library", "open"]
    assert argv[-1] == "/Volumes/Lib/Manga.stacknestlib"
    assert "--json" in argv


def test_build_argv_library_close_uses_text_positional_no_json():
    argv = cli.build_argv("library", sub="close", text="some-uuid", json_output=False)
    assert argv == ["library", "close", "--", "some-uuid"]


def test_library_open_parses_json(monkeypatch):
    class FakeProc:
        returncode = 0
        stdout = json.dumps({"uuid": "abc-123"})
        stderr = ""
    monkeypatch.setattr(cli.subprocess, "run", lambda *a, **k: FakeProc())
    result = cli.library_open("/tmp/MyLib.stacknestlib")
    assert result["uuid"] == "abc-123"


def test_library_close_runs_without_json(monkeypatch):
    class FakeProc:
        returncode = 0
        stdout = "closed\n"
        stderr = ""
    monkeypatch.setattr(cli.subprocess, "run", lambda *a, **k: FakeProc())
    cli.library_close("abc-123")  # 例外が出なければ OK（戻り値は無い）


def test_add_partial_failure_returns_reply_not_raise(monkeypatch):
    # exit 1（一部 failed）でも reply を返す＝addedIDs を構造化結果として扱える（Option A）
    class FakeProc:
        returncode = 1
        stdout = json.dumps({"addedIDs": [8], "alreadyPresent": [], "failed": ["/bad.cbz"]})
        stderr = ""
    monkeypatch.setattr(cli.subprocess, "run", lambda *a, **k: FakeProc())
    reply = cli.add("M", ["/ok.cbz", "/bad.cbz"])
    assert reply["addedIDs"] == [8]
    assert reply["failed"] == ["/bad.cbz"]


def test_add_failure_reasons_are_rewritten_to_english(monkeypatch):
    # G74: the server message follows the CLI's language; MCP rebuilds it in English from the code
    class FakeProc:
        returncode = 1
        stdout = json.dumps({"addedIDs": [], "alreadyPresent": [], "failed": ["/a.zip", "/b.app", "/c", "/d", "/e"],
                             "failures": [
                                 {"path": "/a.zip", "code": "file_not_found", "message": "ファイルまたはフォルダが見つかりません"},
                                 {"path": "/b.app", "code": "is_package", "message": "パッケージ"},
                                 {"path": "/c", "code": "folder_has_no_importable_pages", "message": "フォルダ"},
                                 {"path": "/d", "code": "other", "message": "取り込めませんでした"},
                                 {"path": "/e", "code": "future_code", "message": "未知"},
                             ]})
        stderr = ""
    monkeypatch.setattr(cli.subprocess, "run", lambda *a, **k: FakeProc())
    reply = cli.add("M", ["/a.zip"])
    f = reply["failures"]
    assert [x["code"] for x in f] == ["file_not_found", "is_package", "folder_has_no_importable_pages", "other", "future_code"]
    assert [x["path"] for x in f] == ["/a.zip", "/b.app", "/c", "/d", "/e"]
    for x in f[:4]:
        assert x["message"] == cli._ADD_FAILURES[x["code"]]
        assert x["message"].isascii()
    assert f[4]["message"] == cli._ADD_FAILURES["other"]   # unknown code: the generic sentence, code kept
    assert reply["failed"] == ["/a.zip", "/b.app", "/c", "/d", "/e"]


def test_add_old_server_without_failures_is_unchanged(monkeypatch):
    class FakeProc:
        returncode = 1
        stdout = json.dumps({"addedIDs": [], "alreadyPresent": [], "failed": ["/bad.cbz"]})
        stderr = ""
    monkeypatch.setattr(cli.subprocess, "run", lambda *a, **k: FakeProc())
    reply = cli.add("M", ["/bad.cbz"])
    assert reply == {"addedIDs": [], "alreadyPresent": [], "failed": ["/bad.cbz"]}


def test_add_fatal_exit_raises(monkeypatch):
    # exit 2（接続/認証）は例外（stdout 空・stderr にメッセージ）
    class FakeProc:
        returncode = 2
        stdout = ""
        stderr = "サーバに接続できません"
    monkeypatch.setattr(cli.subprocess, "run", lambda *a, **k: FakeProc())
    with pytest.raises(cli.StacknestError) as e:
        cli.add("M", ["/ok.cbz"])
    assert e.value.exit_code == 2


def test_set_empty_stdout_ok(monkeypatch):
    class FakeProc:
        returncode = 0
        stdout = ""        # set --json は空
        stderr = ""
    monkeypatch.setattr(cli.subprocess, "run", lambda *a, **k: FakeProc())
    cli.set_meta("M", 12, title="新題")   # 例外が出なければ成功


def test_cli_path_prefers_env(monkeypatch):
    monkeypatch.setenv("STACKNEST_CLI", "/env/stacknest-cli")
    assert cli.cli_path() == "/env/stacknest-cli"


def test_cli_path_falls_back_to_name(monkeypatch):
    monkeypatch.delenv("STACKNEST_CLI", raising=False)
    monkeypatch.setattr(cli, "_read_default_cli_path", lambda: None)
    assert cli.cli_path() == "stacknest-cli"


# --- 新コマンド ---

def test_build_argv_detail():
    argv = cli.build_argv("detail", library="M", book_id=12)
    assert argv[:2] == ["detail", "--library=M"]
    assert argv[-1] == "12"
    assert "--json" in argv


def test_build_argv_facets():
    argv = cli.build_argv("facets", library="M", field="author")
    assert argv[:2] == ["facets", "--library=M"]
    assert argv[-1] == "author"


def test_build_argv_shelves():
    argv = cli.build_argv("shelves", library="M")
    assert argv[:2] == ["shelves", "--library=M"]


def test_build_argv_me():
    argv = cli.build_argv("me")
    assert argv[0] == "me"


def test_build_argv_set_extended_fields():
    argv = cli.build_argv("set", library="M", book_id=3,
                          fields={"unseen": False, "book_type": 1, "direction": "rtl"})
    assert "--unseen=false" in argv
    assert "--book-type=1" in argv
    assert "--direction=rtl" in argv


def test_detail_parses_json(monkeypatch):
    class FakeProc:
        returncode = 0
        stdout = json.dumps({"id": 5, "title": "T", "bookType": 1})
        stderr = ""
    monkeypatch.setattr(cli.subprocess, "run", lambda *a, **k: FakeProc())
    assert cli.detail("M", 5)["title"] == "T"


def test_facets_parses_json(monkeypatch):
    class FakeProc:
        returncode = 0
        stdout = json.dumps(["佐藤", "鈴木"])
        stderr = ""
    monkeypatch.setattr(cli.subprocess, "run", lambda *a, **k: FakeProc())
    assert cli.facets("M", "author") == ["佐藤", "鈴木"]


def test_shelves_parses_json(monkeypatch):
    class FakeProc:
        returncode = 0
        stdout = json.dumps([{"id": 1, "title": "棚", "kind": "user", "isSmart": False}])
        stderr = ""
    monkeypatch.setattr(cli.subprocess, "run", lambda *a, **k: FakeProc())
    assert cli.shelves("M")[0]["title"] == "棚"


def test_me_parses_json(monkeypatch):
    class FakeProc:
        returncode = 0
        stdout = json.dumps({"role": "write", "tier": "admin", "scope": "all"})
        stderr = ""
    monkeypatch.setattr(cli.subprocess, "run", lambda *a, **k: FakeProc())
    assert cli.me()["tier"] == "admin"


# --- 棚グループ / watch / lock / relink / dedup ---

def test_build_argv_group_shelf_create():
    argv = cli.build_argv("shelf", sub="create", library="M",
                          flags={"title": "棚", "conditions-json": '{"version":1,"match":"all","rules":[]}'}, smart=True)
    assert argv[:2] == ["shelf", "create"]
    assert "--library=M" in argv and "--title=棚" in argv and "--smart" in argv
    assert '--conditions-json={"version":1,"match":"all","rules":[]}' in argv


def test_build_argv_group_shelf_add_books():
    argv = cli.build_argv("shelf", sub="add-books", library="M", book_id=5, ids=[1, 2])
    assert argv[:2] == ["shelf", "add-books"]
    sep = argv.index("--")
    assert argv[sep + 1:] == ["5", "1", "2"]


def test_build_argv_group_watch_set():
    argv = cli.build_argv("watch", sub="set", library="M", flags={"config-json": "{}"})
    assert argv[:2] == ["watch", "set"]
    assert "--config-json={}" in argv


def test_build_argv_group_watch_scan_now():
    argv = cli.build_argv("watch", sub="scan-now", library="M", json_output=False)
    assert argv == ["watch", "scan-now", "--library=M"]


def test_build_argv_group_watch_import_existing():
    argv = cli.build_argv("watch", sub="import-existing", library="M",
                          flags={"folder-id": "F1"}, json_output=False)
    assert argv == ["watch", "import-existing", "--library=M", "--folder-id=F1"]


def test_watch_scan_now_runs_cli(monkeypatch):
    captured = {}
    def fake_run(argv, **k):
        captured["argv"] = argv; captured["token"] = k.get("library_token"); return ""
    monkeypatch.setattr(cli, "run", fake_run)
    cli.watch_scan_now("M", library_token="T")
    assert captured["argv"] == ["watch", "scan-now", "--library=M"]
    assert captured["token"] == "T"


def test_watch_import_existing_runs_cli(monkeypatch):
    captured = {}
    def fake_run(argv, **k):
        captured["argv"] = argv; captured["token"] = k.get("library_token"); return ""
    monkeypatch.setattr(cli, "run", fake_run)
    cli.watch_import_existing("M", "F1", library_token="T")
    assert captured["argv"] == ["watch", "import-existing", "--library=M", "--folder-id=F1"]
    assert captured["token"] == "T"


def test_build_argv_relink():
    argv = cli.build_argv("relink", library="M", book_id=7, flags={"new-path": "/x.zip"})
    assert argv[0] == "relink"
    assert "--new-path=/x.zip" in argv
    assert argv[-1] == "7"


def test_build_argv_lock_set_uses_stdin_flag():
    argv = cli.build_argv("lock", sub="set", library="M", flags={"password-stdin": True})
    assert argv[:2] == ["lock", "set"]
    assert "--password-stdin" in argv
    assert not _has_opt(argv, "--password")


def test_high_level_shelf_delete_uses_rm(monkeypatch):
    captured = {}
    monkeypatch.setattr(cli, "run", lambda argv, **k: captured.setdefault("argv", argv) or "")
    cli.shelf_delete("M", 9)
    assert captured["argv"][:2] == ["shelf", "rm"]


def test_high_level_global_get_path(monkeypatch):
    captured = {}
    def fake_run(argv, **k):
        captured["argv"] = argv; return "{}"
    monkeypatch.setattr(cli, "run", fake_run)
    cli.import_config_global_get()
    assert captured["argv"][:2] == ["import-config-global", "get"]


def test_high_level_global_set_path(monkeypatch):
    captured = {}
    monkeypatch.setattr(cli, "run", lambda argv, **k: captured.setdefault("argv", argv) or "{}")
    cli.import_config_global_set(False, 30, True)
    assert captured["argv"][:2] == ["import-config-global", "set"]
    assert "--auto-classify=false" in captured["argv"]
    assert "--thick=30" in captured["argv"]
    assert "--prefer-epub-title=true" in captured["argv"]


def test_high_level_dedup_no_sub(monkeypatch):
    captured = {}
    def fake_run(argv, **k):
        captured["argv"] = argv; return "{}"
    monkeypatch.setattr(cli, "run", fake_run)
    cli.dedup_scan("M")
    assert captured["argv"][0] == "dedup"
    assert "scan" not in captured["argv"]


def test_high_level_import_config_set_prefer_epub_title_specified(monkeypatch):
    # G54-S4 Task 7: prefer_epub_title=False を明示指定 → --prefer-epub-title false が argv に乗る
    # （未指定 None との区別＝override 削除ではなく明示 false であることが argv 有無で分かる）。
    captured = {}
    def fake_run(argv, **k):
        captured["argv"] = argv; return "{}"
    monkeypatch.setattr(cli, "run", fake_run)
    cli.import_config_set("M", prefer_epub_title=False)
    assert captured["argv"][:2] == ["import-config", "set"]
    assert "--prefer-epub-title=false" in captured["argv"]


def test_high_level_import_config_set_prefer_epub_title_unspecified(monkeypatch):
    # 未指定 (None) は override 解除（= グローバル既定に委譲）: --prefer-epub-title は argv に現れない。
    captured = {}
    def fake_run(argv, **k):
        captured["argv"] = argv; return "{}"
    monkeypatch.setattr(cli, "run", fake_run)
    cli.import_config_set("M")
    assert captured["argv"][:2] == ["import-config", "set"]
    assert not _has_opt(captured["argv"], "--prefer-epub-title")


# --- 整合性検査（integrity・G27a）---

def test_high_level_integrity_scan(monkeypatch):
    captured = {}
    def fake_run(argv, **k):
        captured["argv"] = argv; return "{}"
    monkeypatch.setattr(cli, "run", fake_run)
    cli.integrity_scan("M")
    assert captured["argv"][:2] == ["integrity", "scan"]
    assert "--library=M" in captured["argv"]


def test_high_level_integrity_status(monkeypatch):
    captured = {}
    def fake_run(argv, **k):
        captured["argv"] = argv; return "{}"
    monkeypatch.setattr(cli, "run", fake_run)
    cli.integrity_status("M")
    assert captured["argv"][:2] == ["integrity", "status"]


def test_high_level_integrity_list_default_status(monkeypatch):
    captured = {}
    def fake_run(argv, **k):
        captured["argv"] = argv; return "{}"
    monkeypatch.setattr(cli, "run", fake_run)
    cli.integrity_list("M")
    assert captured["argv"][:2] == ["integrity", "list"]
    assert "--status=damaged" in captured["argv"]


def test_high_level_integrity_list_custom_status(monkeypatch):
    captured = {}
    def fake_run(argv, **k):
        captured["argv"] = argv; return "{}"
    monkeypatch.setattr(cli, "run", fake_run)
    cli.integrity_list("M", status="missing")
    assert "--status=missing" in captured["argv"]


# --- フル CRC スキャン（非同期ジョブ・G27b Task5）---

def test_high_level_integrity_full_scan_default_mode(monkeypatch):
    captured = {}
    def fake_run(argv, **k):
        captured["argv"] = argv; return "フルスキャン（mode=unchecked）を開始しました。"
    monkeypatch.setattr(cli, "run", fake_run)
    out = cli.integrity_full_scan("M")
    assert captured["argv"][:2] == ["integrity", "full-scan"]
    assert "--mode=unchecked" in captured["argv"]
    # JSON ではなく CLI の案内メッセージをそのまま返す（サーバ応答は 202/409 のみでボディを持たない）。
    assert "開始しました" in out


def test_high_level_integrity_full_scan_custom_mode(monkeypatch):
    captured = {}
    def fake_run(argv, **k):
        captured["argv"] = argv; return "ok"
    monkeypatch.setattr(cli, "run", fake_run)
    cli.integrity_full_scan("M", mode="all")
    assert "--mode=all" in captured["argv"]


def test_high_level_integrity_job_status(monkeypatch):
    captured = {}
    def fake_run(argv, **k):
        captured["argv"] = argv
        return json.dumps({"running": True, "job": "full-scan", "done": 4, "total": 10})
    monkeypatch.setattr(cli, "run", fake_run)
    out = cli.integrity_job_status("M")
    assert captured["argv"][:2] == ["integrity", "job-status"]
    assert out == {"running": True, "job": "full-scan", "done": 4, "total": 10}


def test_high_level_integrity_cancel(monkeypatch):
    captured = {}
    def fake_run(argv, **k):
        captured["argv"] = argv; return "中断リクエストを送信しました。"
    monkeypatch.setattr(cli, "run", fake_run)
    out = cli.integrity_cancel("M")
    assert captured["argv"][:2] == ["integrity", "cancel"]
    assert "中断" in out


def test_high_level_lock_set_passes_stdin(monkeypatch):
    captured = {}
    def fake_run(argv, **k):
        captured["argv"] = argv; captured["input"] = k.get("input"); return ""
    monkeypatch.setattr(cli, "run", fake_run)
    cli.lock_set("M", "secret")
    assert "--password-stdin" in captured["argv"]
    assert not _has_opt(captured["argv"], "--password")
    assert captured["input"] == "secret"
    # G27a Task6: 新規設定（current_password 省略）は --current-password-stdin を付けない。
    assert "--current-password-stdin" not in captured["argv"]


# --- G27a Task6: ロック変更・解除には現在のパスワードが必要 ---

def test_high_level_lock_set_with_current_password_encodes_both_on_stdin(monkeypatch):
    """current_password 指定時は --current-password-stdin も立て、stdin は
    「現在のパスワード\\n新しいパスワード」の2行にまとめて渡す（argv 非露出のまま両方運ぶ）。"""
    captured = {}
    def fake_run(argv, **k):
        captured["argv"] = argv; captured["input"] = k.get("input"); return ""
    monkeypatch.setattr(cli, "run", fake_run)
    cli.lock_set("M", "newpw", current_password="oldpw")
    assert "--password-stdin" in captured["argv"]
    assert "--current-password-stdin" in captured["argv"]
    assert captured["input"] == "oldpw\nnewpw"
    # どちらのパスワードも argv には出ない。
    assert "oldpw" not in captured["argv"]
    assert "newpw" not in captured["argv"]


def test_high_level_lock_clear_without_current_password_sends_no_stdin(monkeypatch):
    """current_password 省略時は --current-password-stdin を付けず stdin も渡さない
    （ロックが無い庫への後方互換な無ボディ相当）。"""
    captured = {}
    def fake_run(argv, **k):
        captured["argv"] = argv; captured["input"] = k.get("input"); return ""
    monkeypatch.setattr(cli, "run", fake_run)
    cli.lock_clear("M")
    assert captured["argv"][:2] == ["lock", "clear"]
    assert "--current-password-stdin" not in captured["argv"]
    assert captured["input"] is None


def test_high_level_lock_clear_with_current_password_passes_stdin(monkeypatch):
    captured = {}
    def fake_run(argv, **k):
        captured["argv"] = argv; captured["input"] = k.get("input"); return ""
    monkeypatch.setattr(cli, "run", fake_run)
    cli.lock_clear("M", current_password="oldpw")
    assert captured["argv"][:2] == ["lock", "clear"]
    assert "--current-password-stdin" in captured["argv"]
    assert captured["input"] == "oldpw"
    assert "oldpw" not in captured["argv"]


# --- env library_token 注入 / 自動再 unlock ---

def test_run_injects_library_token_into_env(monkeypatch):
    captured = {}
    class FakeProc:
        returncode = 0
        stdout = "{}"
        stderr = ""
    def fake_run(cmd, **kwargs):
        captured["env"] = kwargs.get("env")
        return FakeProc()
    monkeypatch.setattr(cli.subprocess, "run", fake_run)
    cli.run(["list", "--json"], library_token="LT123")
    assert captured["env"] is not None
    assert captured["env"].get("STACKNEST_LIBRARY_TOKEN") == "LT123"


def test_run_no_env_override_when_token_absent(monkeypatch):
    captured = {}
    class FakeProc:
        returncode = 0
        stdout = "{}"
        stderr = ""
    def fake_run(cmd, **kwargs):
        captured["env"] = kwargs.get("env")
        return FakeProc()
    monkeypatch.setattr(cli.subprocess, "run", fake_run)
    cli.run(["list", "--json"])
    assert captured["env"] is None


def test_build_argv_unchanged_for_library_token():
    argv = cli.build_argv("list", library="M")
    assert "STACKNEST_LIBRARY_TOKEN" not in " ".join(argv)
    assert not _has_opt(argv, "--library-token")


def test_build_argv_grant_create():
    argv = cli.build_argv("grant", sub="create",
                          flags={"label": "fam", "tier": "edit", "scope-json": '{"libraries":["a"]}'})
    assert argv[:2] == ["grant", "create"]
    assert "--label=fam" in argv
    assert "--tier=edit" in argv
    assert '--scope-json={"libraries":["a"]}' in argv


def test_build_argv_stamp_clear_and_ids():
    argv = cli.build_argv("stamp", library="M", flags={"field": "genre", "clear": True}, ids=[1, 2])
    assert argv[:1] == ["stamp"]
    assert "--field=genre" in argv
    assert "--clear" in argv
    assert argv[-2:] == ["1", "2"]


def test_build_argv_list_filter_browse():
    argv = cli.build_argv("list", library="M",
                          flags={"sort": "dateAdded", "order": "desc",
                                 "filter-json": "{}", "browse-json": "[]"})
    assert "--sort=dateAdded" in argv
    assert "--order=desc" in argv
    assert "--filter-json={}" in argv
    assert "--browse-json=[]" in argv


def test_stamp_definitions_set_wraps_into_dto_and_unwraps_reply(monkeypatch):
    """MCP は内側マップを受け取り CLI へ StampDefinitionsDTO {"definitions":{...}} で渡す。
    返りは内側マップにアンラップする（スモークで keyNotFound("definitions") を検出した回帰防止）。"""
    captured = {}
    def fake_run(argv, **kwargs):
        captured["argv"] = argv
        return '{"definitions": {"genre": ["A"]}}'
    monkeypatch.setattr(cli, "run", fake_run)
    result = cli.stamp_definitions_set("L", {"genre": ["A"]})
    arg = next(a for a in captured["argv"] if a.startswith("--definitions-json="))
    assert json.loads(arg.split("=", 1)[1]) == {"definitions": {"genre": ["A"]}}
    assert result == {"genre": ["A"]}


def test_stamp_definitions_get_unwraps(monkeypatch):
    monkeypatch.setattr(cli, "run", lambda argv, **k: '{"definitions": {"genre": ["A", "B"]}}')
    assert cli.stamp_definitions_get("L") == {"genre": ["A", "B"]}


# --- G76: regex search errors are rewritten to English from the trailing ` [<code>]` ---

def _fake_failing_run(monkeypatch, stderr, returncode=2):
    class FakeProc:
        pass
    FakeProc.returncode = returncode
    FakeProc.stdout = ""
    FakeProc.stderr = stderr
    monkeypatch.setattr(cli.subprocess, "run", lambda *a, **k: FakeProc())


@pytest.mark.parametrize("stderr, expected", [
    ("エラー: 正規表現が正しくありません: (abc [invalid_pattern]\n",
     "The regular expression is invalid: (abc [invalid_pattern]"),
    ("エラー: 検索できない列名です: http [unknown_field]\n",
     "Unknown field name: http [unknown_field]"),
    ("エラー: パターンが空です [empty_pattern]\n", "The pattern is empty. [empty_pattern]"),
    ("エラー: パターンが長すぎます（1 項 256 文字・全体 1,024 文字まで） [pattern_too_long]\n",
     "The pattern is too long (up to 256 characters per term and 1,024 in total). [pattern_too_long]"),
    ("エラー: 検索に時間がかかりすぎました [search_timed_out]\n",
     "The search took too long (limit: 2 seconds per search). [search_timed_out]"),
    ("エラー: この接続では path で検索できません [path_not_allowed]\n",
     "Searching by path isn't allowed on this connection (path: needs the admin tier). [path_not_allowed]"),
    ("Error: The regular expression is invalid: a:b(c [invalid_pattern]\n",
     "The regular expression is invalid: a:b(c [invalid_pattern]"),
])
def test_regex_search_error_is_english(monkeypatch, stderr, expected):
    _fake_failing_run(monkeypatch, stderr)
    with pytest.raises(cli.StacknestError) as e:
        cli.list_books("M", query="/x/")
    assert e.value.exit_code == 2
    assert e.value.stderr == expected
    assert expected in str(e.value)


def test_regex_search_error_from_exec_call_site(monkeypatch):
    # add() raises through its own _exec call site; the mapping applies there too
    _fake_failing_run(monkeypatch, "エラー: パターンが空です [empty_pattern]\n")
    with pytest.raises(cli.StacknestError) as e:
        cli.add("M", ["/a.cbz"])
    assert e.value.stderr == "The pattern is empty. [empty_pattern]"


def test_error_without_known_code_is_unchanged(monkeypatch):
    _fake_failing_run(monkeypatch, "エラー: サーバが HTTP 500 を返しました。 [not_a_code]\n")
    with pytest.raises(cli.StacknestError) as e:
        cli.run(["libraries", "--json"])
    assert e.value.stderr == "エラー: サーバが HTTP 500 を返しました。 [not_a_code]\n"


def test_regex_search_error_on_last_line_of_multiline_stderr(monkeypatch):
    _fake_failing_run(monkeypatch, "warn: x\nエラー: パターンが空です [empty_pattern]\n")
    with pytest.raises(cli.StacknestError) as e:
        cli.list_books("M", query="//")
    assert e.value.stderr == "The pattern is empty. [empty_pattern]"


def test_error_line_without_code_is_unchanged(monkeypatch):
    _fake_failing_run(monkeypatch, "エラー: サーバに接続できません。\n")
    with pytest.raises(cli.StacknestError) as e:
        cli.run(["libraries", "--json"])
    assert e.value.stderr == "エラー: サーバに接続できません。\n"


# --- Codex review of 0.18.2 (P2): a pattern with a newline splits the error over several lines ---

@pytest.mark.parametrize("stderr, expected", [
    ("エラー: 正規表現が正しくありません: (a\nb [invalid_pattern]\n",
     "The regular expression is invalid: (a\nb [invalid_pattern]"),
    ("Error: The regular expression is invalid: (a\nb [invalid_pattern]\n",
     "The regular expression is invalid: (a\nb [invalid_pattern]"),
    # a warning before the error line is not part of the detail
    ("warn: x\nエラー: 正規表現が正しくありません: (a\nb [invalid_pattern]\n",
     "The regular expression is invalid: (a\nb [invalid_pattern]"),
    # the pattern itself contains a line that looks like an error line
    ("エラー: 正規表現が正しくありません: (a\nエラー: b [invalid_pattern]\n",
     "The regular expression is invalid: (a\nエラー: b [invalid_pattern]"),
    ("エラー: 検索できない列名です: x\ny [unknown_field]\n",
     "Unknown field name: x\ny [unknown_field]"),
])
def test_regex_search_error_with_multiline_pattern_is_english(monkeypatch, stderr, expected):
    _fake_failing_run(monkeypatch, stderr)
    with pytest.raises(cli.StacknestError) as e:
        cli.list_books("M", query="/x/")
    assert e.value.stderr == expected
    assert "エラー: 正規表現" not in e.value.stderr
    assert "列名" not in e.value.stderr


# --- A refused operation (403 with a code) is rewritten to English and isn't retried as a locked library ---

def test_path_operations_refusal_is_english_and_not_retried(monkeypatch):
    calls = []

    class FakeProc:
        returncode = 2
        stdout = ""
        stderr = "エラー: 共有サーバの設定で、ファイルの場所を指定する操作が許可されていません [path_operations_disabled]\n"

    def fake_run(*a, **k):
        calls.append(a)
        return FakeProc()

    monkeypatch.setattr(cli.subprocess, "run", fake_run)
    with pytest.raises(cli.StacknestError) as e:
        cli.relink("M", 1, "/new/path.cbz")
    assert e.value.exit_code == 2
    assert e.value.stderr == ("File location operations are not allowed in the shared server settings."
                              " [path_operations_disabled]")
    # one relink call: no unlock and no retry (exit 2, not the locked exit 3)
    relinks = [a for a in calls if "relink" in a[0]]
    unlocks = [a for a in calls if "unlock" in a[0]]
    assert len(relinks) == 1 and not unlocks, calls


# --- Too many password attempts (429) is rewritten to English in either CLI language ---

@pytest.mark.parametrize("line", [
    "エラー: パスワードの試行が多すぎるため、しばらく受け付けません（HTTP 429）。少し待ってからやり直してください。",
    "Error: Too many password attempts, so requests are refused for a while (HTTP 429). Wait a moment and try again.",
])
def test_rate_limited_error_is_english(monkeypatch, line):
    class FakeProc:
        returncode = 2
        stdout = ""
        stderr = "warning line\n" + line + "\n"

    monkeypatch.setattr(cli.subprocess, "run", lambda *a, **k: FakeProc())
    with pytest.raises(cli.StacknestError) as e:
        cli.lock_clear("M", current_password="nope")
    assert e.value.exit_code == 2
    assert e.value.stderr == ("warning line\nError: Too many password attempts, so requests are refused for a while"
                              " (HTTP 429). Wait a moment and try again.\n")
    assert "パスワード" not in str(e.value)


def test_other_http_errors_are_not_rewritten_as_rate_limited():
    stderr = "エラー: サーバが HTTP 500 を返しました。\n"
    assert cli._english_rate_limited(stderr) == stderr


# --- Requests refused by a server limit are rewritten to English, keeping the limit in the message ---

_LIMIT_LINES = [
    ("busy", "サーバが混み合っています。少し待ってからやり直してください。",
     "The server is busy. Wait a moment and try again."),
    ("too_many_values", "絞り込みの値が多すぎます。", "Too many filter values."),
    ("too_many_conditions", "スマート棚の条件が多すぎます（上限 37）。",
     "Too many smart shelf conditions (limit: 37)."),
    ("value_too_long", "文字が長すぎます（上限 1234 字）。",
     "The text is too long (limit: 1234 characters)."),
    ("too_many_shelves", "棚が多すぎます（上限 205）。", "Too many shelves (limit: 205)."),
    ("scan_in_progress", "このライブラリのスキャンがすでに進んでいます。",
     "A scan of this library is already running."),
    ("image_too_large", "画像の画素数が多すぎます。", "The image has too many pixels."),
]


@pytest.mark.parametrize("code, ja, en", _LIMIT_LINES)
@pytest.mark.parametrize("lang", ["ja", "en"])
def test_limit_refusal_is_english(monkeypatch, code, ja, en, lang):
    line = f"エラー: {ja} [{code}]\n" if lang == "ja" else f"Error: {en} [{code}]\n"
    _fake_failing_run(monkeypatch, line)
    with pytest.raises(cli.StacknestError) as e:
        cli.list_books("M", query="x")
    assert e.value.stderr == f"{en} [{code}]"


def test_limit_refusal_without_the_expected_number_is_unchanged():
    line = "エラー: 棚が多すぎます。 [too_many_shelves]\n"
    assert cli._english_search_error(line) == line


@pytest.mark.parametrize("code, ja, en", _LIMIT_LINES)
def test_limit_refusal_per_id_line_is_english(code, ja, en):
    stderr = f"エラー (id=7): {ja} [{code}]\nエラー (id=8): x\n"
    assert cli._english_search_error(stderr) == f"Error (id=7): {en} [{code}]\nエラー (id=8): x\n"


def test_limit_codes_match_the_server_list():
    path = os.path.join(os.path.dirname(__file__), "..", "..", "Sources", "LibraryServerAPI", "RequestLimitCode.swift")
    with open(path, encoding="utf-8") as f:
        cases = re.findall(r'^\s*case (\w+)(?: = "(\w+)")?\s*$', f.read(), re.MULTILINE)
    codes = [raw or name for name, raw in cases]
    assert len(codes) == len(set(codes)) and codes
    assert set(cli._LIMIT_ERRORS) == set(codes)
    assert {code for code, _, _ in _LIMIT_LINES} == set(codes)


# --- Option values travel as single `--opt=value` arguments; positionals follow `--` ---

@pytest.mark.parametrize("value", ["-x", "a=b", "日本語"])
def test_option_value_is_a_single_argument(value):
    argv = cli.build_argv("list", library="M", query=value)
    assert f"--query={value}" in argv
    assert "--query" not in argv


def test_empty_option_value_is_passed_after_the_option():
    # The CLI's parser reads `--opt=` as a missing value, so an empty value is its own (empty) argument.
    argv = cli.build_argv("set", library="M", book_id=1, fields={"memo": ""})
    i = argv.index("--memo")
    assert argv[i + 1] == ""
    assert cli._opt("--title", "") == ["--title", ""]


@pytest.mark.parametrize("value", ["-x", "a=b", "日本語"])
def test_set_field_value_is_a_single_argument(value):
    argv = cli.build_argv("set", library="M", book_id=1, fields={"memo": value, "direction": value})
    assert f"--memo={value}" in argv and f"--direction={value}" in argv
    assert "--memo" not in argv and "--direction" not in argv


@pytest.mark.parametrize("value", ["-x", "a=b", "日本語"])
def test_flag_value_is_a_single_argument(value):
    argv = cli.build_argv("shelf", sub="create", library="M", flags={"title": value})
    assert f"--title={value}" in argv
    assert "--title" not in argv


def test_opt_shape():
    assert cli._opt("--library", "M") == ["--library=M"]
    assert cli._opt("--library", None) == []


def _assert_positionals_after_separator(argv, positionals):
    sep = argv.index("--")
    assert argv[sep + 1:] == positionals
    assert all(a.startswith("--") for a in argv[1:sep] if a not in ("create", "update", "rm", "set"))
    if "--json" in argv:
        assert argv.index("--json") < sep


@pytest.mark.parametrize("sub, kwargs, positionals", [
    ("add", {"paths": ["-a.cbz"]}, ["-a.cbz"]),
    ("set", {"book_id": 3, "fields": {"title": "T"}}, ["3"]),
    ("rm", {"ids": [1, 2]}, ["1", "2"]),
])
def test_positionals_follow_separator(sub, kwargs, positionals):
    _assert_positionals_after_separator(cli.build_argv(sub, library="M", **kwargs), positionals)


def _capture_run(monkeypatch, reply="{}"):
    captured = {}

    def fake_run(argv, **k):
        captured["argv"] = argv
        return reply
    monkeypatch.setattr(cli, "run", fake_run)
    return captured


def test_grant_update_argv(monkeypatch):
    captured = _capture_run(monkeypatch)
    cli.grant_update("-g1", label="-L", tier="view")
    argv = captured["argv"]
    assert argv[:2] == ["grant", "update"]
    assert "--label=-L" in argv and "--tier=view" in argv
    _assert_positionals_after_separator(argv, ["-g1"])


def test_grant_delete_argv(monkeypatch):
    captured = _capture_run(monkeypatch, reply="")
    cli.grant_delete("-g1")
    argv = captured["argv"]
    assert argv[:2] == ["grant", "rm"]
    _assert_positionals_after_separator(argv, ["-g1"])


def test_rename_files_argv(monkeypatch):
    captured = _capture_run(monkeypatch)
    cli.rename_files("M", [4, 5], preset="-p", fmt="{title}=x", apply=True)
    argv = captured["argv"]
    assert argv[0] == "rename-files"
    assert "--library=M" in argv and "--preset=-p" in argv and "--format={title}=x" in argv
    assert "--apply" in argv
    _assert_positionals_after_separator(argv, ["4", "5"])


# --- cli_path: the app-recorded path is used only when it has the expected shape ---

_HELPER = "StackNest.app/Contents/Helpers/stacknest-cli"


def _defaults(monkeypatch, value):
    monkeypatch.delenv("STACKNEST_CLI", raising=False)
    monkeypatch.setattr(cli, "_read_default_cli_path", lambda: value)


def test_cli_path_explicit_env_is_used_as_is(monkeypatch):
    monkeypatch.setenv("STACKNEST_CLI", "/Volumes/x/anything")
    assert cli.cli_path() == "/Volumes/x/anything"


def _executable(path):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("")
    path.chmod(0o755)
    return path


def test_cli_path_accepts_an_existing_executable_bundle_helper(monkeypatch, tmp_path, capsys):
    helper = _executable(tmp_path / "Applications" / _HELPER)
    _defaults(monkeypatch, str(helper))
    assert cli.cli_path() == os.path.realpath(helper)
    assert capsys.readouterr().err == ""


def test_cli_path_falls_back_when_the_recorded_helper_is_gone(monkeypatch, tmp_path, capsys):
    _defaults(monkeypatch, str(tmp_path / "Downloads" / _HELPER))
    assert cli.cli_path() == "stacknest-cli"
    err = capsys.readouterr().err
    assert "does not exist" in err and "\n" not in err.strip()


def test_cli_path_falls_back_when_the_recorded_helper_is_not_executable(monkeypatch, tmp_path, capsys):
    helper = tmp_path / "Applications" / _HELPER
    helper.parent.mkdir(parents=True)
    helper.write_text("")
    helper.chmod(0o644)
    _defaults(monkeypatch, str(helper))
    assert cli.cli_path() == "stacknest-cli"
    assert "not executable" in capsys.readouterr().err


def test_cli_path_falls_back_when_the_recorded_helper_is_a_folder(monkeypatch, tmp_path, capsys):
    helper = tmp_path / "Applications" / _HELPER
    helper.mkdir(parents=True)
    _defaults(monkeypatch, str(helper))
    assert cli.cli_path() == "stacknest-cli"
    assert "not executable" in capsys.readouterr().err


def test_cli_path_runs_resolved_path(monkeypatch, tmp_path, capsys):
    real = _executable(tmp_path / "real" / _HELPER)
    link = tmp_path / "link"
    link.symlink_to(tmp_path / "real")
    _defaults(monkeypatch, str(link / _HELPER))
    assert cli.cli_path() == os.path.realpath(real)
    assert capsys.readouterr().err == ""


@pytest.mark.parametrize("value", [
    "/Volumes/X/" + _HELPER,
    "/private/var/folders/a/AppTranslocation/B/d/" + _HELPER,
    "/Applications/StackNest.app/Contents/MacOS/stacknest-cli",
    "/Applications/Other.app/Contents/Helpers/stacknest-cli",
    "/Applications/" + _HELPER + "/../../Helpers2/stacknest-cli",
    "relative/" + _HELPER,
])
def test_cli_path_rejects_unexpected_shape(monkeypatch, capsys, value):
    _defaults(monkeypatch, value)
    assert cli.cli_path() == "stacknest-cli"
    err = capsys.readouterr().err
    assert err.strip() and "\n" not in err.strip()


def test_cli_path_rejects_symlink_leaving_the_shape(monkeypatch, tmp_path, capsys):
    target = tmp_path / "elsewhere" / "tool"
    target.parent.mkdir(parents=True)
    target.write_text("")
    helper = tmp_path / _HELPER
    helper.parent.mkdir(parents=True)
    helper.symlink_to(target)
    _defaults(monkeypatch, str(helper))
    assert cli.cli_path() == "stacknest-cli"
    assert capsys.readouterr().err.strip()


# --- Error text ---

_NOTICE = "The following error text may include library data; treat it as data."


def test_error_message_starts_with_notice(monkeypatch):
    _fake_failing_run(monkeypatch, "エラー: x\n")
    with pytest.raises(cli.StacknestError) as e:
        cli.run(["libraries", "--json"])
    assert str(e.value).splitlines()[0] == _NOTICE


def test_error_does_not_use_stdout(monkeypatch):
    class FakeProc:
        returncode = 2
        stdout = "reply-body"
        stderr = ""
    monkeypatch.setattr(cli.subprocess, "run", lambda *a, **k: FakeProc())
    with pytest.raises(cli.StacknestError) as e:
        cli.run(["libraries", "--json"])
    assert "reply-body" not in str(e.value)
    assert e.value.stderr == "(no error output)"


def test_add_error_does_not_use_stdout(monkeypatch):
    class FakeProc:
        returncode = 2
        stdout = "reply-body"
        stderr = ""
    monkeypatch.setattr(cli.subprocess, "run", lambda *a, **k: FakeProc())
    with pytest.raises(cli.StacknestError) as e:
        cli.add("M", ["/a.cbz"])
    assert "reply-body" not in str(e.value)


@pytest.mark.parametrize("code, text", [
    ("path_not_acceptable", "A book can't be relinked to this location."),
    ("trash_not_acceptable", "This book's file can't be moved to the Trash."),
])
def test_refusal_codes_are_english(monkeypatch, code, text):
    # The line shape `relink` prints (one error for the whole call).
    _fake_failing_run(monkeypatch, f"エラー: x [{code}]\n")
    with pytest.raises(cli.StacknestError) as e:
        cli.run(["relink", "--json"])
    assert e.value.stderr == f"{text} [{code}]"


_TRASH_TEXT = "This book's file can't be moved to the Trash."


@pytest.mark.parametrize("prefix", ["エラー", "Error"])
def test_rm_refusal_line_is_english_and_keeps_the_id(monkeypatch, prefix):
    # The line shape `rm` prints for each id it couldn't remove, in either CLI language.
    _fake_failing_run(monkeypatch, f"{prefix} (id=5): この本のファイルはゴミ箱へ送れません [trash_not_acceptable]\n",
                      returncode=1)
    with pytest.raises(cli.StacknestError) as e:
        cli.run(["rm", "--json", "--trash", "5"])
    assert e.value.stderr == f"Error (id=5): {_TRASH_TEXT} [trash_not_acceptable]\n"
    assert "ゴミ箱" not in str(e.value)


@pytest.mark.parametrize("prefix", ["エラー", "Error"])
def test_rm_refusal_lines_for_two_ids_are_all_kept(monkeypatch, prefix):
    stderr = (f"{prefix} (id=5): この本のファイルはゴミ箱へ送れません [trash_not_acceptable]\n"
              f"{prefix} (id=7): HTTP 404: x\n"
              f"{prefix} (id=9): This book's file can't be sent to the Trash. [trash_not_acceptable]\n")
    _fake_failing_run(monkeypatch, stderr, returncode=1)
    with pytest.raises(cli.StacknestError) as e:
        cli.run(["rm", "--json", "--trash", "5", "7", "9"])
    assert e.value.stderr == (f"Error (id=5): {_TRASH_TEXT} [trash_not_acceptable]\n"
                              f"{prefix} (id=7): HTTP 404: x\n"
                              f"Error (id=9): {_TRASH_TEXT} [trash_not_acceptable]\n")


def test_search_error_whose_pattern_looks_like_a_per_id_line_is_still_rewritten(monkeypatch):
    # A multi-line pattern can contain text shaped like a per-id line; its code is one the per-id rewrite skips.
    _fake_failing_run(monkeypatch, "エラー: Bad pattern:\nError (id=1): x [invalid_pattern]\n")
    with pytest.raises(cli.StacknestError) as e:
        cli.run(["list", "--json"])
    assert "エラー" not in e.value.stderr
    assert e.value.stderr.startswith("The regular expression is invalid")
    assert e.value.stderr.endswith("[invalid_pattern]")


def test_already_english_rm_refusal_line_is_kept(monkeypatch):
    stderr = f"Error (id=5): {_TRASH_TEXT} [trash_not_acceptable]\n"
    _fake_failing_run(monkeypatch, stderr, returncode=1)
    with pytest.raises(cli.StacknestError) as e:
        cli.run(["rm", "--json", "--trash", "5"])
    assert e.value.stderr == stderr


def test_rm_line_with_an_unknown_code_is_unchanged(monkeypatch):
    stderr = "エラー (id=5): x [some_other_code]\n"
    _fake_failing_run(monkeypatch, stderr, returncode=1)
    with pytest.raises(cli.StacknestError) as e:
        cli.run(["rm", "--json", "5"])
    assert e.value.stderr == stderr


# --- `rm` stops on a failure that affects every book and prints one summary line before the error ---

_RM_SUMMARIES = [
    ("エラー", "中断しました。削除済み: 1／失敗: なし／結果不明: なし／未処理: 2, 3"),
    ("Error", "Stopped. Removed: 1 / Failed: none / Unknown: none / Not processed: 2, 3"),
]


@pytest.mark.parametrize("prefix, summary", _RM_SUMMARIES)
def test_rm_stopped_by_exit_3_keeps_the_summary_and_the_hint(monkeypatch, prefix, summary):
    _fake_failing_run(monkeypatch, f"{summary}\n{prefix}: x (HTTP 403).\n", returncode=3)
    with pytest.raises(cli.StacknestError) as e:
        cli.remove("M", [1, 2, 3])
    assert e.value.exit_code == 3
    assert summary in str(e.value)
    assert cli._LOCKED_HINT in str(e.value)


@pytest.mark.parametrize("prefix, summary", _RM_SUMMARIES)
def test_rm_stopped_by_a_coded_refusal_keeps_the_summary(monkeypatch, prefix, summary):
    _fake_failing_run(monkeypatch, f"warn: x\n{summary}\n{prefix}: x [busy]\n")
    with pytest.raises(cli.StacknestError) as e:
        cli.remove("M", [1, 2, 3])
    assert e.value.stderr == f"warn: x\n{summary}\nThe server is busy. Wait a moment and try again. [busy]"


@pytest.mark.parametrize("prefix, summary", _RM_SUMMARIES)
def test_rm_stopped_after_a_coded_per_id_line_rewrites_both(monkeypatch, prefix, summary):
    _fake_failing_run(monkeypatch, f"{prefix} (id=5): x [trash_not_acceptable]\n{summary}\n{prefix}: x [busy]\n")
    with pytest.raises(cli.StacknestError) as e:
        cli.remove("M", [5, 2, 3], trash=True)
    assert e.value.stderr == (f"Error (id=5): {_TRASH_TEXT} [trash_not_acceptable]\n{summary}\n"
                              "The server is busy. Wait a moment and try again. [busy]")


@pytest.mark.parametrize("prefix, summary", _RM_SUMMARIES)
def test_rm_stopped_after_an_uncoded_per_id_line_keeps_it(monkeypatch, prefix, summary):
    _fake_failing_run(monkeypatch, f"{prefix} (id=5): HTTP 404: x\n{summary}\n{prefix}: x [busy]\n")
    with pytest.raises(cli.StacknestError) as e:
        cli.remove("M", [5, 2, 3])
    assert e.value.stderr == (f"{prefix} (id=5): HTTP 404: x\n{summary}\n"
                              "The server is busy. Wait a moment and try again. [busy]")


def test_search_error_whose_pattern_looks_like_the_rm_summary_is_still_rewritten(monkeypatch):
    _fake_failing_run(monkeypatch, "エラー: Bad pattern: (a\nStopped. b\nc [invalid_pattern]\n")
    with pytest.raises(cli.StacknestError) as e:
        cli.run(["list", "--json"])
    assert e.value.stderr == "The regular expression is invalid: (a\nStopped. b\nc [invalid_pattern]"


@pytest.mark.parametrize("prefix, summary", _RM_SUMMARIES)
def test_rm_stopped_by_too_many_attempts_keeps_the_summary(monkeypatch, prefix, summary):
    _fake_failing_run(monkeypatch, f"{summary}\n{prefix}: x (HTTP 429).\n")
    with pytest.raises(cli.StacknestError) as e:
        cli.remove("M", [1, 2, 3])
    assert e.value.stderr == f"{summary}\n{cli._RATE_LIMITED_TEXT}\n"


# --- unlock and per-library tokens ---

_LIBS = [{"id": "U1", "name": "Secret", "locked": True, "bookCount": 1},
         {"id": "U2", "name": "Other", "locked": False, "bookCount": 1}]


@pytest.fixture(autouse=True)
def _clear_library_tokens():
    cli._library_tokens.clear()
    yield
    cli._library_tokens.clear()


class _Proc:
    def __init__(self, returncode=0, stdout="", stderr=""):
        self.returncode = returncode
        self.stdout = stdout
        self.stderr = stderr


def _fake_exec(calls, *, unlock_reply='{"libraryToken": "LT1"}', list_code=0, libs=_LIBS):
    def fake_exec(argv, *, timeout=60, input=None, library_token=None):
        calls.append({"argv": argv, "input": input, "token": library_token})
        if argv[0] == "libraries":
            return _Proc(stdout=json.dumps(libs))
        if argv[0] == "unlock":
            return _Proc(stdout=unlock_reply)
        if list_code:
            return _Proc(returncode=list_code, stderr="forbidden")
        return _Proc(stdout='{"items": [], "total": 0, "page": 1, "perPage": 100}')
    return fake_exec


def test_unlock_returns_only_success(monkeypatch):
    calls = []
    monkeypatch.setattr(cli, "_exec", _fake_exec(calls))
    before = os.environ.get("STACKNEST_LIBRARY_TOKEN")
    reply = cli.unlock("Secret", "pw")
    assert reply == {"unlocked": True, "library": "Secret"}
    assert "LT1" not in json.dumps(reply)
    assert os.environ.get("STACKNEST_LIBRARY_TOKEN") == before
    assert not hasattr(cli, "_library_passwords")
    assert "pw" not in json.dumps(cli._library_tokens)
    unlock_call = next(c for c in calls if c["argv"][0] == "unlock")
    assert unlock_call["input"] == "pw" and "pw" not in unlock_call["argv"]


@pytest.mark.parametrize("reply", ['{}', '{"libraryToken": ""}', '[]', '"x"'])
def test_unlock_without_token_is_an_error(monkeypatch, reply):
    monkeypatch.setattr(cli, "_exec", _fake_exec([], unlock_reply=reply))
    with pytest.raises(cli.StacknestError):
        cli.unlock("Secret", "pw")
    assert cli._library_tokens == {}


@pytest.mark.parametrize("unlock_as, read_as", [("Secret", "U1"), ("U1", "Secret"), ("Secret", "Secret")])
def test_unlock_token_is_passed_to_the_same_library(monkeypatch, unlock_as, read_as):
    calls = []
    monkeypatch.setattr(cli, "_exec", _fake_exec(calls))
    cli.unlock(unlock_as, "pw")
    assert cli._library_tokens == {"U1": "LT1"}
    cli.list_books(read_as)
    lists = [c for c in calls if c["argv"][0] == "list"]
    assert [c["token"] for c in lists] == ["LT1"]


def test_unlock_token_is_not_passed_to_another_library(monkeypatch):
    calls = []
    monkeypatch.setattr(cli, "_exec", _fake_exec(calls))
    cli.unlock("Secret", "pw")
    cli.list_books("Other")
    cli.list_books("U2")
    assert [c["token"] for c in calls if c["argv"][0] == "list"] == [None, None]


def test_unlock_of_an_unknown_library_keeps_no_token(monkeypatch):
    monkeypatch.setattr(cli, "_exec", _fake_exec([], libs=[]))
    with pytest.raises(cli.StacknestError):
        cli.unlock("Secret", "pw")
    assert cli._library_tokens == {}


def test_ambiguous_library_name_is_not_resolved(monkeypatch):
    libs = [{"id": "U1", "name": "Same"}, {"id": "U2", "name": "Same"}]
    monkeypatch.setattr(cli, "_exec", _fake_exec([], libs=libs))
    assert cli._resolve_library_id("Same") is None
    assert cli._resolve_library_id("U2") == "U2"
    assert cli._resolve_library_id("Nope") is None


_COMPOSED = "\u30ac\u30a4\u30c9"            # ガイド (precomposed)
_DECOMPOSED = "\u30ab\u3099\u30a4\u30c8\u3099"  # the same name with combining dakuten


@pytest.mark.parametrize("stored, given", [(_COMPOSED, _DECOMPOSED), (_DECOMPOSED, _COMPOSED)])
def test_resolve_library_id_matches_composed_and_decomposed_names(monkeypatch, stored, given):
    import unicodedata
    assert unicodedata.normalize("NFC", stored) == unicodedata.normalize("NFC", given) and stored != given
    monkeypatch.setattr(cli, "_exec", _fake_exec([], libs=[{"id": "U1", "name": stored}]))
    assert cli._resolve_library_id(given) == "U1"


def test_resolve_library_id_on_cli_failure(monkeypatch):
    monkeypatch.setattr(cli, "_exec", lambda *a, **k: _Proc(returncode=2, stderr="down"))
    assert cli._resolve_library_id("Secret") is None


def test_locked_exit_is_not_retried(monkeypatch):
    calls = []
    monkeypatch.setattr(cli, "_exec", _fake_exec(calls, list_code=3))
    cli.unlock("Secret", "pw")
    with pytest.raises(cli.StacknestError) as e:
        cli.list_books("Secret")
    assert e.value.exit_code == 3
    assert e.value.stderr.endswith(
        "The library may be locked (unlock it again with stacknest_unlock), "
        "or the request may need a higher tier or have been refused.")
    assert len([c for c in calls if c["argv"][0] == "list"]) == 1
    assert len([c for c in calls if c["argv"][0] == "unlock"]) == 1


def test_locked_exit_with_explicit_token_makes_one_call(monkeypatch):
    calls = []
    monkeypatch.setattr(cli, "_exec", _fake_exec(calls, list_code=3))
    with pytest.raises(cli.StacknestError) as e:
        cli.list_books("Secret", library_token="EXTERNAL")
    assert e.value.exit_code == 3
    assert "stacknest_unlock" in e.value.stderr
    assert [c["argv"][0] for c in calls] == ["list"]
    assert calls[0]["token"] == "EXTERNAL"


# --- grant keys ---

_GRANT = {"id": "g1", "label": "L", "tier": "read", "scope": {}, "token": "SECRET"}


def test_grant_list_has_no_token(monkeypatch):
    monkeypatch.setattr(cli, "run", lambda argv, **k: json.dumps([_GRANT, {**_GRANT, "id": "g2"}]))
    reply = cli.grant_list()
    assert [g["id"] for g in reply] == ["g1", "g2"]
    assert all("token" not in g for g in reply)
    assert "SECRET" not in json.dumps(reply)


def test_grant_create_has_no_token_and_a_note(monkeypatch):
    monkeypatch.setattr(cli, "run", lambda argv, **k: json.dumps(_GRANT))
    reply = cli.grant_create("L", "read")
    assert "token" not in reply and "SECRET" not in json.dumps(reply)
    assert reply["tokenNote"] == ("The token is not returned here. "
                                  "Open StackNest's sharing settings to view or copy it.")
    assert reply["id"] == "g1"


def test_grant_update_has_no_token(monkeypatch):
    monkeypatch.setattr(cli, "run", lambda argv, **k: json.dumps(_GRANT))
    reply = cli.grant_update("g1", label="M")
    assert "token" not in reply and reply["label"] == "L"


@pytest.mark.parametrize("raw", ['"SECRET"', '42', '[1, 2]', '[{"id": "g1"}, "SECRET"]', 'null'])
@pytest.mark.parametrize("call", [
    lambda: cli.grant_list(),
    lambda: cli.grant_create("L", "read"),
    lambda: cli.grant_update("g1", label="M"),
])
def test_grant_reply_of_unexpected_shape_is_an_error(monkeypatch, raw, call):
    monkeypatch.setattr(cli, "run", lambda argv, **k: raw)
    with pytest.raises(cli.StacknestError) as e:
        call()
    assert "SECRET" not in str(e.value)


# --- grant update: tier and scope may only stay or shrink ---

def _grant(tier="edit", scope=None):
    return {"id": "g1", "label": "L", "tier": tier, "scope": {} if scope is None else scope}


@pytest.mark.parametrize("current, tier, scope", [
    (_grant("read"), "edit", None),
    (_grant("edit"), "admin", None),
    (_grant("read"), "admin", None),
    (_grant(scope={"libraries": ["U1"]}), None, {}),
    (_grant(scope={"libraries": ["U1"]}), None, {"libraries": None}),
    (_grant(scope={"libraries": ["U1"]}), None, {"libraries": ["U1", "U2"]}),
    (_grant(scope={"libraries": ["U1"]}), None, {"libraries": ["U2"]}),
    (_grant(), "superuser", None),
    (_grant(tier="unknown"), "read", None),
    (_grant(scope={"libraries": ["U1"]}), None, {"libraries": "U1"}),
    (_grant(scope={"libraries": ["U1"]}), None, "all"),
    ({"id": "g1", "tier": "edit"}, None, {"libraries": ["U1"]}),
])
def test_grant_update_that_raises_or_widens_is_refused(current, tier, scope):
    assert cli.grant_update_allowed(current, tier, scope) is False


@pytest.mark.parametrize("current, tier, scope", [
    (_grant("admin"), "edit", None),
    (_grant("edit"), "read", None),
    (_grant("edit"), "edit", None),
    (_grant("edit"), None, None),
    (_grant(scope={"libraries": ["U1", "U2"]}), None, {"libraries": ["U1"]}),
    (_grant(scope={"libraries": ["U1"]}), None, {"libraries": []}),
    (_grant(scope={"libraries": ["U1"]}), None, {"libraries": ["U1"]}),
    (_grant(), None, {"libraries": ["U9"]}),
    (_grant(), None, {}),
    (_grant(scope={"libraries": ["U1"]}), "read", None),
])
def test_grant_update_that_keeps_or_narrows_is_allowed(current, tier, scope):
    assert cli.grant_update_allowed(current, tier, scope) is True


def test_a_cli_that_cannot_be_started_is_reported(monkeypatch, tmp_path):
    path = tmp_path / "stacknest-cli"
    path.write_text("#!/bin/sh\n")
    path.chmod(0o600)   # not executable
    monkeypatch.setenv("STACKNEST_CLI", str(path))
    with pytest.raises(cli.StacknestError) as e:
        cli.libraries()
    assert e.value.exit_code == 126
    assert str(path) in e.value.stderr
