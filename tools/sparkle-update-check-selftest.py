#!/usr/bin/env python3
"""Offline cases for tools/sparkle-update-check.py.

    python3 -I tools/sparkle-update-check-selftest.py [path/to/sparkle-update-check.py]

Builds baseline/after/logs fixtures in temporary folders. No VM, no network.
"""

import contextlib
import copy
import importlib.util
import io
import json
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
target = Path(sys.argv[1]) if len(sys.argv) > 1 else HERE / "sparkle-update-check.py"
spec = importlib.util.spec_from_file_location("sparkle_update_check", target)
suc = importlib.util.module_from_spec(spec)
spec.loader.exec_module(suc)

TRIGGER = "2026-11-21 10:00:00"
B_HASH = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
A_HASH = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
HOST = 500
cases = 0

LAYOUT = {
    "schema": 1,
    "windows": [{
        "id": "W1", "frame": {"x": 0, "y": 0, "width": 800, "height": 600}, "selectedSessionID": "S1",
        "sessions": [
            {"id": "S1", "title": "SparkleTest", "focusedPaneID": "P1", "projectID": "PR1",
             "projectSymbol": "hammer", "projectSymbolName": None,
             "background": {"image": "bg.png", "opacity": 0.3, "terminalOpacity": 0.7},
             "layout": {"split": {"id": "X1", "direction": "horizontal", "ratio": 0.5,
                                  "first": {"pane": {"_0": {"id": "P1", "isHidden": False, "activeTabID": "T1",
                                                             "tabs": [{"id": "T1"}, {"id": "T2"}]}}},
                                  "second": {"pane": {"_0": {"id": "P2", "isHidden": False, "activeTabID": "T3",
                                                              "tabs": [{"id": "T3"}]}}}}}},
            {"id": "S2", "title": "s2", "focusedPaneID": "P3",
             "layout": {"pane": {"_0": {"id": "P3", "isHidden": False, "activeTabID": "T4",
                                         "tabs": [{"id": "T4"}, {"id": "T5"}]}}}},
        ],
    }],
}


def ps_row(pid, ppid, stat, tty, comm):
    return f"{pid:>5} {ppid:>5} {pid:>5} {stat:<4} {tty:<8} Sat Nov 21 09:59:00 2026 {comm}"


BASE_PS = [
    ps_row(1, 0, "Ss", "??", "/sbin/launchd"),
    ps_row(HOST, 1, "Ss", "??", "/Applications/Batty Beta.app/Contents/Resources/bin/BattyHost"),
    ps_row(601, HOST, "Ss", "ttys001", "/bin/zsh"),
    ps_row(602, HOST, "Ss", "ttys002", "/bin/zsh"),
    ps_row(603, 602, "S", "ttys002", "sleep"),
    ps_row(700, 1, "S", "??", "/Applications/Batty Beta.app/Contents/MacOS/Batty Beta"),
]


def write_snapshot(d, app_pid, version, hosts, ps, counter, final=None):
    d.mkdir(parents=True)
    (d / "terminal-layout.json").write_text(json.dumps(LAYOUT))
    (d / "topology.json").write_text(json.dumps({"pid": app_pid, "windows": [{"id": "W1", "sessions": [
        {"id": "S1", "root": {"split": {"left": {"pane": {"id": "P1", "tabs": [{"id": "T1"}, {"id": "T2"}]}},
                                        "right": {"pane": {"id": "P2", "tabs": [{"id": "T3"}]}}}}},
        {"id": "S2", "root": {"leaf": {"pane": {"id": "P3", "tabs": [{"id": "T4"}, {"id": "T5"}]}}}}]}]}))
    (d / "app.txt").write_text(f"pid={app_pid}\nversion={version}\n")
    (d / "host.txt").write_text("".join(f"pid={p}\nExecutable=/x/BattyHost\nCDHash={h}\n" for p, h in hosts))
    (d / "ps.txt").write_text("\n".join(ps) + "\n")
    (d / "counter.txt").write_text("".join(f"{i}\n" for i in range(1, counter + 1)))
    if final is not None:
        (d / "counter-final.txt").write_text("".join(f"{i}\n" for i in final))
    (d / "pids").mkdir()
    (d / "pids" / "counter").write_text("602\n")
    (d / "pids" / "p1b").write_text("601\n")


def build(tmp, mutate=None):
    root = Path(tmp)
    spec_ = {
        "after_ps": list(BASE_PS[:-1]) + [ps_row(800, 1, "S", "??", "/Applications/Batty Beta.app/Contents/MacOS/Batty Beta")],
        "after_hosts": [(HOST, B_HASH)],
        "after_layout": copy.deepcopy(LAYOUT),
        "final": list(range(1, 21)),
        "logs": [f"2026-11-21 10:00:30.000 I  Batty Beta[800:1] [co.sstools.Batty.beta:HostRestore] restore: tabs=5 attach=5 exited=0 fresh=0 placed=5 helperSessions=5"],
        "write_after": True,
        "after_app": (800, "101"),
        "crash": None,
        "crashes_folder": True,
        "broker": "fresh",
        "broker_pids": ("900", "901"),
        # #0726 D6/#0808: exiter Tabs T4 (x42) and T5 (x43), a Reminder on S2.
        "exit_stream": [
            "2026-11-21 10:00:05.000 I  BattyHost[500:1] [co.sstools.Batty.beta:HostSupervisor] reaped session=T5 pid=661 status=43",
            "2026-11-21 10:00:12.000 I  BattyHost[500:1] [co.sstools.Batty.beta:HostSupervisor] reaped session=T4 pid=660 status=42",
            "2026-11-21 10:00:31.000 N  Batty Beta[800:1] [co.sstools.Batty.beta:HostTerminalBridge] exited while away tab=T5 status=43",
            "2026-11-21 10:00:31.100 N  Batty Beta[800:1] [co.sstools.Batty.beta:HostTerminalBridge] exited tab=T4 status=42",
        ],
        "exitpids": {"x42": 660, "x43": 661},
        "reminders": '{"reminders": [{"id": "R1", "sessionID": "S2", "text": "sparkle-reminder"}]}',
        "quit": "exited secs=3",
        "launches": ["counter 602", "p1b 601", "x42 660", "x43 661"],
    }
    if mutate:
        mutate(spec_)
    write_snapshot(root / "baseline", 700, "100", [(HOST, A_HASH)], BASE_PS, 5)
    if spec_["write_after"]:
        write_snapshot(root / "after", *spec_["after_app"], spec_["after_hosts"], spec_["after_ps"], 10, spec_["final"])
        (root / "after" / "terminal-layout.json").write_text(json.dumps(spec_["after_layout"]))
        for old, new in spec_.get("live", []):
            f = root / "after" / "topology.json"
            f.write_text(f.read_text().replace(old, new))
        if spec_["broker"] is not None:
            (root / "after" / "broker.txt").write_text(spec_["broker"] + "\n")
        (root / "after" / "broker-pid.txt").write_text(spec_["broker_pids"][1] + "\n")
    (root / "baseline" / "broker-pid.txt").write_text(spec_["broker_pids"][0] + "\n")
    (root / "logs").mkdir()
    if spec_["crashes_folder"]:
        (root / "crashes").mkdir()
    if spec_["crash"]:
        (root / "crashes" / spec_["crash"]).write_text("{}")
    (root / "exittabs").mkdir()
    (root / "exittabs" / "x42").write_text("T4 42\n")
    (root / "exittabs" / "x43").write_text("T5 43\n")
    (root / "exitpids").mkdir()
    for k, v in spec_["exitpids"].items():
        (root / "exitpids" / k).write_text(f"{v}\n")
    (root / "reminder-session.txt").write_text("S2\n")
    (root / "quit.txt").write_text(spec_["quit"] + "\n")
    (root / "defaults.txt").write_text("{\n}\n")
    if spec_["launches"] is not None:
        (root / "launches.txt").write_text("\n".join(spec_["launches"]) + "\n")
    if spec_["write_after"]:
        (root / "after" / "reminders.json").write_text(spec_["reminders"])
    (root / "logs" / "stream.log").write_text("\n".join(spec_["exit_stream"]) + "\n")
    (root / "logs" / "restore.log").write_text(
        "2026-11-21 09:50:00.000 I  Batty Beta[700:1] restore: tabs=0 attach=0 exited=0 fresh=0\n"
        + "\n".join(spec_["logs"]) + "\n")
    return root


def run(mutate=None, mode="relaunch", extra=()):
    with tempfile.TemporaryDirectory() as tmp:
        root = build(tmp, mutate)
        out, err = io.StringIO(), io.StringIO()
        argv = ["--mode", mode, "--baseline", str(root / "baseline"), "--after", str(root / "after"),
                "--logs", str(root / "logs"), "--expect-build", "101", "--b-host-cdhash", B_HASH,
                "--trigger-time", TRIGGER, "--out", str(root / "out"), *extra]
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            code = suc.main(argv)
        checks = json.loads((root / "out" / "checks.json").read_text()) if (root / "out" / "checks.json").exists() else None
        return code, out.getvalue(), err.getvalue(), checks


def first_fail(checks):
    return next((c for c in checks if not c["passed"]), None)


def expect(name, cond, info=""):
    global cases
    cases += 1
    if not cond:
        print(f"FAIL {name} {info}")
        sys.exit(1)
    print(f"ok   {name}")


code, out, err, checks = run()
expect("all_checks_pass", code == 0 and all(c["passed"] for c in checks), out + err)


def helper_unavailable(s):
    s["logs"] = ["2026-11-21 10:00:20.000 E  Batty Beta[800:1] setCodeSigningRequirement failed: -67065",
                 "2026-11-21 10:00:21.000 N  Batty Beta[800:1] restore: helper unavailable; 5 restored tabs start fresh"]
    s["after_hosts"] = [(HOST, A_HASH)]
code, out, err, checks = run(helper_unavailable)
ff = first_fail(checks)
expect("helper_unavailable_fails_helper_connection_first",
       code == 1 and ff["name"] == "helper-connection" and ff["detail"].startswith("helper unavailable after update: restore: helper unavailable (-67065 seen 1x;"), out)

RESTORE_OK = "2026-11-21 10:00:30.000 I  Batty Beta[800:1] [co.sstools.Batty.beta:HostRestore] restore: tabs=5 attach=5 exited=0 fresh=0 placed=5 helperSessions=5"


def nudge_then_attach(s):
    s["logs"] = ["2026-11-21 10:00:20.000 E  Batty Beta[800:1] xpc_support_check_token: -67065",
                 "2026-11-21 10:00:22.000 I  Batty Beta[800:1] [co.sstools.Batty.beta:HostClient] connected to helper pid=900 version=0716.1",
                 RESTORE_OK]
code, out, err, checks = run(nudge_then_attach)
expect("rejection_then_attach_passes", code == 0 and all(c["passed"] for c in checks), out + err)


def rejection_no_connect(s):
    s["logs"] = ["2026-11-21 10:00:20.000 E  Batty Beta[800:1] xpc_support_check_token: -67065",
                 "2026-11-21 10:00:40.000 N  Batty Beta[800:1] terminal helper connection: unavailable(\"x\")",
                 RESTORE_OK]
code, out, err, checks = run(rejection_no_connect)
ff = first_fail(checks)
expect("rejection_without_later_connect_fails", code == 1 and ff["name"] == "helper-connection" and "no later connect" in ff["detail"] and "-67065 seen 1x" in ff["detail"], out)


def fallback_line(s):
    s["logs"] = ["2026-11-21 10:00:22.000 I  Batty Beta[800:1] connected to helper pid=900 version=0716.1",
                 "2026-11-21 10:00:23.000 N  Batty Beta[800:1] helper unavailable; tab=T falls back to an in-process PTY",
                 RESTORE_OK]
code, out, err, checks = run(fallback_line)
ff = first_fail(checks)
expect("in_process_fallback_fails", code == 1 and ff["name"] == "helper-connection" and "in-process PTY" in ff["detail"], out)


def restore_unavailable(s):
    s["logs"] = ["2026-11-21 10:00:22.000 I  Batty Beta[800:1] connected to helper pid=900 version=0716.1",
                 "2026-11-21 10:00:21.000 N  Batty Beta[800:1] restore: helper unavailable; 5 restored tabs start fresh",
                 RESTORE_OK]
code, out, err, checks = run(restore_unavailable)
ff = first_fail(checks)
expect("restore_helper_unavailable_fails", code == 1 and ff["name"] == "helper-connection" and "restore: helper unavailable" in ff["detail"], out)


def counter_gap(s):
    s["final"] = [1, 2, 3, 5, 6, 7, 8, 9, 10, 11, 12]
code, out, _, checks = run(counter_gap)
expect("counter_gap_fails", code == 1 and first_fail(checks)["name"] == "counter", out)


def counter_stuck(s):
    s["final"] = list(range(1, 11))
code, out, _, checks = run(counter_stuck)
expect("counter_not_growing_fails", code == 1 and first_fail(checks)["name"] == "counter", out)


def reparented(s):
    s["after_ps"] = [r if not r.lstrip().startswith("602 ") else ps_row(602, 1, "Ss", "ttys002", "/bin/zsh") for r in s["after_ps"]]
code, out, _, checks = run(reparented)
expect("shell_reparented_to_launchd_fails", code == 1 and first_fail(checks)["name"] == "shell-pids", out)


def zombie(s):
    s["after_ps"] = s["after_ps"] + [ps_row(650, HOST, "Z", "??", "<defunct>")]
code, out, _, checks = run(zombie)
expect("zombie_row_fails", code == 1 and first_fail(checks)["name"] == "orphans", out)


def second_host(s):
    s["after_ps"] = s["after_ps"] + [ps_row(501, 1, "Ss", "??", "/Applications/Batty Beta.app/Contents/Resources/bin/BattyHost")]
code, out, _, checks = run(second_host)
expect("second_battyhost_fails", code == 1 and first_fail(checks)["name"] == "orphans", out)


def topology_changed(s):
    s["after_layout"]["windows"][0]["sessions"].pop()
code, out, _, checks = run(topology_changed)
expect("topology_changed_fails", code == 1 and first_fail(checks)["name"] == "topology", out)


def project_lost(s):
    sess = s["after_layout"]["windows"][0]["sessions"][0]
    sess["projectID"] = None
    sess["projectSymbol"] = None
code, out, _, checks = run(project_lost)
expect("project_link_lost_fails", code == 1 and first_fail(checks)["name"] == "project-link", out)


def cdhash_mismatch(s):
    s["after_hosts"] = [(HOST, A_HASH)]
code, out, _, checks = run(cdhash_mismatch)
expect("host_cdhash_mismatch_fails", code == 1 and first_fail(checks)["name"] == "host-binary", out)


def no_after(s):
    s["write_after"] = False
code, out, err, checks = run(no_after)
expect("missing_after_snapshot_is_error_exit_2", code == 2 and checks is None and "missing" in err, err)


def app_pid_unchanged(s):
    s["after_app"] = (700, "101")
code, out, _, checks = run(app_pid_unchanged)
expect("app_pid_unchanged_fails_app_version", code == 1 and first_fail(checks)["name"] == "app-version", out)


def wrong_build(s):
    s["after_app"] = (800, "100")
code, out, _, checks = run(wrong_build)
expect("wrong_build_fails_app_version", code == 1 and first_fail(checks)["name"] == "app-version", out)


def fresh_tabs(s):
    s["logs"] = ["2026-11-21 10:00:30.000 I  Batty Beta[800:1] [co.sstools.Batty.beta:HostRestore] restore: tabs=5 attach=3 exited=0 fresh=2 placed=5 helperSessions=3"]
code, out, _, checks = run(fresh_tabs)
expect("restore_line_fresh_tabs_fails_restore_attach", code == 1 and first_fail(checks)["name"] == "restore-attach", out)


def no_restore(s):
    s["logs"] = []
code, out, _, checks = run(no_restore)
# Since #0716 helper-connection also requires a restore with attach, so it
# fails first; restore-attach still reports the missing line.
expect("no_restore_line_fails_restore_attach", code == 1 and any(c["name"] == "restore-attach" and not c["passed"] for c in checks), out)


def crash(s):
    s["crash"] = "BattyHost-2026-11-21-100040.ips"
code, out, _, checks = run(crash)
expect("crash_report_fails_crashes", code == 1 and first_fail(checks)["name"] == "crashes", out)


code, out, _, checks = run()
expect("broker_fresh_passes", code == 0 and next(c for c in checks if c["name"] == "broker-fresh")["passed"], out)


def broker_stale(s):
    s["broker"] = "broker-stale"
code, out, _, checks = run(broker_stale)
expect("broker_stale_fails_broker_fresh", checks is not None and code == 1
       and first_fail(checks)["name"] == "broker-fresh" and "broker-stale" in first_fail(checks)["detail"], out)


def broker_pid_unchanged(s):
    s["broker_pids"] = ("900", "900")
code, out, _, checks = run(broker_pid_unchanged)
expect("broker_pid_unchanged_fails_broker_fresh", code == 1 and first_fail(checks)["name"] == "broker-fresh", out)


def no_broker_txt(s):
    s["broker"] = None
code, out, err, checks = run(no_broker_txt)
expect("missing_broker_txt_is_error_exit_2", code == 2 and checks is None and "broker.txt" in err, err)


def everything_wrong(s):
    helper_unavailable(s)
    counter_gap(s)
    topology_changed(s)
code, out, _, checks = run(everything_wrong)
names = [c["name"] for c in checks]
fails = [c["name"] for c in checks if not c["passed"]]
expect("checks_run_in_fixed_order",
       names == suc.CHECK_ORDER and fails[0] == "helper-connection"
       and fails.index("topology") < fails.index("counter")
       and out.splitlines()[0] == "PASS app-version", out)


# --- update extras (#0726 D6, #0808, #0805) ---------------------------------------

def status_zero(s):
    s["exit_stream"][1] = s["exit_stream"][1].replace("status=42", "status=0")
code, out, _, checks = run(status_zero)
ff = first_fail(checks)
expect("exit_status_zero_fails_exit_status", code == 1 and ff["name"] == "exit-status" and "x42: host reaped statuses [0]" in ff["detail"], out)


def app_line_missing(s):
    s["exit_stream"] = s["exit_stream"][:3]
code, out, _, checks = run(app_line_missing)
expect("exit_status_missing_app_line_fails", code == 1 and first_fail(checks)["name"] == "exit-status" and "x42: app exit statuses []" in first_fail(checks)["detail"], out)


def exiter_zombie(s):
    s["after_ps"] = s["after_ps"] + [ps_row(660, HOST, "Z", "??", "<defunct>")]
code, out, _, checks = run(exiter_zombie)
expect("exiter_zombie_fails", code == 1 and any(c["name"] == "exit-status" and not c["passed"] and "is a zombie" in c["detail"] for c in checks), out)


def two_exited(s):
    s["logs"] = ["2026-11-21 10:00:30.000 I  Batty Beta[800:1] restore: tabs=5 attach=3 exited=2 fresh=0"]
code, out, _, checks = run(two_exited)
expect("exiters_counted_as_exited_pass_restore_attach", code == 0, out)


def three_exited(s):
    s["logs"] = ["2026-11-21 10:00:30.000 I  Batty Beta[800:1] restore: tabs=5 attach=2 exited=3 fresh=0"]
code, out, _, checks = run(three_exited)
expect("more_exited_than_exiters_fails_restore_attach", code == 1 and first_fail(checks)["name"] == "restore-attach", out)


def reminder_lost(s):
    s["reminders"] = '{"reminders": []}'
code, out, _, checks = run(reminder_lost)
expect("reminder_lost_fails_reminder_kept", code == 1 and first_fail(checks)["name"] == "reminder-kept", out)


code, out, _, checks = run(mode="onquit")
expect("onquit_adds_quit_alert_and_passes", code == 0 and checks[-1]["name"] == "quit-alert", out)


def quit_stuck(s):
    s["quit"] = "stuck"
code, out, _, checks = run(quit_stuck, mode="onquit")
expect("quit_stuck_fails_quit_alert", code == 1 and first_fail(checks)["name"] == "quit-alert", out)


# --- each program started once ---------------------------------------------------

def program_twice(s):
    s["launches"].append("p1b 690")
code, out, _, checks = run(program_twice)
expect("a_program_started_again_fails", code == 1 and first_fail(checks)["name"] == "launched-once" and "p1b started 2 times" in first_fail(checks)["detail"], out)


def program_not_recorded(s):
    s["launches"].remove("x42 660")
code, out, _, checks = run(program_not_recorded)
expect("a_program_without_a_recorded_start_fails", code == 1 and "no start recorded for x42" in first_fail(checks)["detail"], out)


def launches_missing(s):
    s["launches"] = None
code, _, err, checks = run(launches_missing)
expect("missing_launches_is_error_exit_2", code == 2 and "launches.txt" in err, err)


def app_twice(s):
    s["after_ps"].append(ps_row(801, 1, "S", "??", "/Applications/Batty Beta.app/Contents/MacOS/Batty Beta"))
code, out, _, checks = run(app_twice)
expect("two_running_apps_fail", code == 1 and first_fail(checks)["name"] == "launched-once", out)


def app_reopened(s):
    s["exit_stream"].append("2026-11-21 10:00:28.000 I  Batty Beta[790:1] [co.sstools.Batty.beta:HostRestore] launched")
code, out, _, checks = run(app_reopened)
expect("an_app_opened_twice_fails", code == 1 and first_fail(checks)["name"] == "launched-once", out)


# --- an A of another version (#1293) ----------------------------------------------

def live_tab_changed(s):
    s["live"] = [('"T3"', '"T9"')]


def live_tab_moved(s):
    s["live"] = [('{"id": "T1"}, ', ""), ('{"id": "T3"}', '{"id": "T1"}, {"id": "T3"}')]


def live_list_of_the_old_app(s):
    s["live"] = [('"pid": 800', '"pid": 700')]


def crashes_not_collected(s):
    s["crashes_folder"] = False
code, _, err, _ = run(crashes_not_collected)
expect("no_crashes_folder_is_an_input_error", code == 2 and "crash reports" in err, err)


def broker_pid_unknown(s):
    s["broker_pids"] = ("900", "")
code, out, _, checks = run(broker_pid_unknown)
expect("an_unknown_broker_pid_fails", code == 1 and first_fail(checks)["name"] == "broker-fresh", out)


def live_list_failed(s):
    s["live"] = [('{"pid"', 'error {"pid"')]


for change in (live_tab_changed, live_tab_moved, live_list_of_the_old_app):
    code, out, _, checks = run(change)
    expect(f"{change.__name__}_fails_topology_live", code == 1 and first_fail(checks)["name"] == "topology-live", out)
code, _, err, _ = run(live_list_failed)
expect("a_list_that_failed_is_an_input_error", code == 2 and "topology.json" in err, err)

FROM = ("--from-version", "1.6.6", "--a-host-cdhash", A_HASH)


def from_ok(s):
    s["exit_stream"] += [
        "2026-11-21 10:00:02.000 Df BattyHost[500:1] [co.sstools.Batty.beta:HostReexec] exec /x/BattyHost --resume 8 sessions=5 bytes=100",
        "2026-11-21 10:00:02.100 Df BattyHost[500:2] [co.sstools.Batty.beta:HostSupervisor] resumed from handoff: sessions=5 version=1 previous=1"]


def from_run(change=lambda s: None, extra=FROM, mode="relaunch"):
    def both(s):
        from_ok(s)
        change(s)
    return run(both, mode=mode, extra=extra)


code, out, _, checks = from_run()
expect("from_passes_with_the_handoff_checked", code == 0 and checks[1]["name"] == "old-helper-handoff" and checks[1]["passed"] is True and "N/A" not in out, out)
code, out, _, checks = from_run(mode="onquit")
expect("from_onquit_keeps_quit_alert", code == 0 and any(c["name"] == "quit-alert" and c["passed"] is True for c in checks), out)


def only_b_saves(s):
    s["after_layout"]["projectBases"] = {"S1": "text"}
code, out, _, checks = from_run(only_b_saves)
na = [c for c in checks if c["passed"] is None]
expect("from_reports_a_new_field_as_not_applicable", code == 0 and [c["name"] for c in na] == ["topology/new-fields"]
       and "1.6.6 doesn't save projectBases" in na[0]["detail"] and "N/A topology/new-fields" in out and "PASS topology/" not in out, out)
code, out, _, checks = from_run(only_b_saves, extra=())
expect("a_new_field_within_one_version_still_fails", code == 1 and first_fail(checks)["name"] == "topology", out)


def windows_copy(s):
    s["after_layout"]["windowsWithAllPanes"] = []
code, out, _, checks = from_run(windows_copy)
expect("from_another_copy_of_the_windows_fails_topology", code == 1 and first_fail(checks)["name"] == "topology", out)


def tab_added(s):
    s["after_layout"]["windows"][0]["sessions"][1]["layout"]["pane"]["_0"]["tabs"].append({"id": "T9"})


def field_lost(s):
    del s["after_layout"]["windows"][0]["sessions"][0]["background"]


def tab_id_changed(s):
    s["after_layout"]["windows"][0]["sessions"][1]["layout"]["pane"]["_0"]["tabs"][0]["id"] = "T9"


for change, name in ((topology_changed, "topology"), (tab_added, "topology"), (field_lost, "topology"), (tab_id_changed, "topology"),
                     (project_lost, "project-link"), (reparented, "shell-pids"), (counter_gap, "counter"), (counter_stuck, "counter"),
                     (fresh_tabs, "restore-attach"), (program_twice, "launched-once"), (app_twice, "launched-once"),
                     (cdhash_mismatch, "host-binary"), (crash, "crashes"), (reminder_lost, "reminder-kept"), (status_zero, "exit-status")):
    code, out, _, checks = from_run(change)
    expect(f"from_{change.__name__}_still_fails_{name}", code == 1 and first_fail(checks)["name"] == name, out)


def shell_gone(s):
    s["after_ps"] = [r for r in s["after_ps"] if not r.lstrip().startswith("601 ")]
code, out, _, checks = from_run(shell_gone)
expect("from_a_lost_shell_still_fails", code == 1 and first_fail(checks)["name"] == "shell-pids", out)


def old_helper_ended_all(s):
    s["exit_stream"] = ["2026-11-21 10:00:07.000 E  BattyHost[500:1] replacement can't take this host's state (writes 1, it reads nothing): shutting every Terminal Session down"]
code, out, _, checks = from_run(old_helper_ended_all)
expect("from_an_old_helper_that_ends_all_is_the_first_failure", code == 1 and first_fail(checks)["name"] == "old-helper-handoff"
       and "ended every terminal" in first_fail(checks)["detail"] and "for 5 s" in first_fail(checks)["detail"], out)
code, out, _, checks = run(extra=FROM)
expect("from_without_a_handoff_line_fails", code == 1 and first_fail(checks)["name"] == "old-helper-handoff" and "never handed over" in out, out)


code, out, _, checks = from_run(extra=("--from-version", "1.6.6", "--a-host-cdhash", "c" * 40))
expect("from_a_baseline_with_another_helper_fails", code == 1 and first_fail(checks)["name"] == "old-helper-handoff" and "wasn't A's" in out, out)
code, _, err, _ = from_run(extra=("--from-version", "1.6.6"))
expect("from_without_as_cdhash_is_an_input_error", code == 2 and "--a-host-cdhash" in err, err)
code, _, err, _ = run(extra=("--trigger-time", ""))
expect("no_trigger_time_is_an_input_error", code == 2 and "trigger time" in err, err)


# --- other scenarios ------------------------------------------------------------------

def scenario_run(scenario, prep, after="after", expect_build="101", cdhash=B_HASH, mode="none", extra=()):
    """prep(root) adds the scenario's files on top of a fixture that passes `update`."""
    with tempfile.TemporaryDirectory() as tmp:
        root = build(tmp)
        prep(root)
        out, err = io.StringIO(), io.StringIO()
        argv = ["--scenario", scenario, "--mode", mode, "--baseline", str(root / "baseline"),
                "--after", str(root / after), "--logs", str(root / "logs"), "--expect-build", expect_build,
                "--b-host-cdhash", cdhash, "--trigger-time", TRIGGER, "--out", str(root / "out"), *extra]
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            code = suc.main(argv)
        p = root / "out" / "checks.json"
        checks = json.loads(p.read_text()) if p.exists() else None
        metrics = json.loads((root / "out" / "metrics.json").read_text()) if (root / "out" / "metrics.json").exists() else None
        return code, out.getvalue() + err.getvalue(), checks, metrics


def failing(checks):
    return [c["name"] for c in checks if not c["passed"]]


def add_stream(root, lines):
    with open(root / "logs" / "stream.log", "a") as f:
        f.write("\n".join(lines) + "\n")


def set_restore(root, line):
    (root / "logs" / "restore.log").write_text(line + "\n")
    add_stream(root, [line])


def rewrite_ps(d, rows):
    (d / "ps.txt").write_text("\n".join(rows) + "\n")


NEW_HOST = 510
DOWN_PS = [ps_row(1, 0, "Ss", "??", "/sbin/launchd"),
           ps_row(NEW_HOST, 1, "Ss", "??", "/Applications/Batty Beta.app/Contents/Resources/bin/BattyHost"),
           ps_row(611, NEW_HOST, "Ss", "ttys003", "/bin/zsh"),
           ps_row(800, 1, "S", "??", "/Applications/Batty Beta.app/Contents/MacOS/Batty Beta")]


def downgrade_ok(root):
    (root / "logs" / "stream.log").write_text("")
    for f in ("exittabs", "exitpids"):
        for x in (root / f).iterdir():
            x.unlink()
    add_stream(root, [
        "2026-11-21 10:00:04.000 E  BattyHost[500:1] replacement reads handoff [0], this host writes 1: incompatible",
        "2026-11-21 10:00:04.100 E  BattyHost[500:1] replacement can't take this host's state (writes 1, it reads [0]): shutting every Terminal Session down"])
    set_restore(root, "2026-11-21 10:00:30.000 I  Batty Beta[800:1] restore: tabs=5 attach=0 exited=0 fresh=5")
    rewrite_ps(root / "after", DOWN_PS)
    (root / "after" / "host.txt").write_text(f"pid={NEW_HOST}\nCDHash={B_HASH}\n")


code, out, checks, _ = scenario_run("downgrade", downgrade_ok)
expect("downgrade_passes", code == 0 and all(c["passed"] for c in checks), out)


def downgrade_exec(root):
    downgrade_ok(root)
    add_stream(root, ["2026-11-21 10:00:05.000 N  BattyHost[500:1] exec /x/BattyHost --resume 3 sessions=5 bytes=100"])
code, out, checks, _ = scenario_run("downgrade", downgrade_exec)
expect("downgrade_exec_line_fails_no_exec", code == 1 and failing(checks) == ["no-exec"], out)


def downgrade_zombie(root):
    downgrade_ok(root)
    rewrite_ps(root / "after", DOWN_PS + [ps_row(612, NEW_HOST, "Z", "??", "<defunct>")])
code, out, checks, _ = scenario_run("downgrade", downgrade_zombie)
expect("downgrade_zombie_fails_old_shells_reaped", code == 1 and failing(checks) == ["old-shells-reaped"], out)


def downgrade_shell_alive(root):
    downgrade_ok(root)
    rewrite_ps(root / "after", DOWN_PS + [ps_row(601, 1, "Ss", "ttys001", "/bin/zsh")])
code, out, checks, _ = scenario_run("downgrade", downgrade_shell_alive)
expect("downgrade_old_shell_alive_fails", code == 1 and failing(checks)[0] == "old-shells-reaped", out)


def downgrade_old_host(root):
    downgrade_ok(root)
    rewrite_ps(root / "after", DOWN_PS + [ps_row(HOST, 1, "Ss", "??", "/x/BattyHost")])
code, out, checks, _ = scenario_run("downgrade", downgrade_old_host)
expect("downgrade_old_host_running_fails_old_host_gone", code == 1 and failing(checks)[0] == "old-host-gone", out)


def downgrade_no_log(root):
    downgrade_ok(root)
    (root / "logs" / "stream.log").write_text("")
code, out, checks, _ = scenario_run("downgrade", downgrade_no_log)
expect("downgrade_without_incompatible_line_fails", code == 1 and failing(checks)[0] == "incompatible-logged", out)


def downgrade_attached(root):
    downgrade_ok(root)
    set_restore(root, "2026-11-21 10:00:40.000 I  Batty Beta[800:1] restore: tabs=5 attach=5 exited=0 fresh=0")
code, out, checks, _ = scenario_run("downgrade", downgrade_attached)
expect("downgrade_attach_fails_fresh_in_new_host", code == 1 and failing(checks) == ["fresh-in-new-host"], out)


def downgrade_same_host(root):
    downgrade_ok(root)
    (root / "after" / "host.txt").write_text(f"pid={NEW_HOST}\nCDHash={A_HASH}\n")
code, out, checks, _ = scenario_run("downgrade", downgrade_same_host)
expect("downgrade_a_cdhash_fails_new_host", code == 1 and failing(checks) == ["new-host"], out)


import shutil


def protocol_ok(root):
    mm = root / "mismatch"
    shutil.copytree(root / "baseline", mm)
    rewrite_ps(mm, BASE_PS + [ps_row(710, 1, "S", "??", "/Applications/Batty Beta.app/Contents/MacOS/Batty Beta"),
                              ps_row(720, 710, "Ss", "ttys009", "/bin/zsh")])
    (mm / "app.txt").write_text("pid=710\nversion=100\n")
    (mm / "counter.txt").write_text("".join(f"{i}\n" for i in range(1, 9)))
    (mm / "pids" / "mm1").write_text("720\n")
    (mm / "ping.txt").write_text("ok\n")
    (root / "after" / "app.txt").write_text("pid=800\nversion=100\n")
    (root / "after" / "host.txt").write_text(f"pid={HOST}\nCDHash={A_HASH}\n")
    (root / "recover-time.txt").write_text("2026-11-21 10:00:25\n")
    add_stream(root, ["2026-11-21 10:00:10.000 E  Batty Beta[710:1] helper protocol mismatch: v2",
                      "2026-11-21 10:00:10.100 N  Batty Beta[710:1] terminal helper connection: versionMismatch"])


code, out, checks, _ = scenario_run("protocol", protocol_ok, expect_build="100", cdhash=A_HASH)
expect("protocol_passes", code == 0 and all(c["passed"] for c in checks), out)


def protocol_in_host(root):
    protocol_ok(root)
    rewrite_ps(root / "mismatch", BASE_PS + [ps_row(710, 1, "S", "??", "/x/Batty Beta"), ps_row(720, HOST, "Ss", "ttys009", "/bin/zsh")])
code, out, checks, _ = scenario_run("protocol", protocol_in_host, expect_build="100", cdhash=A_HASH)
expect("protocol_new_tab_in_host_fails", code == 1 and failing(checks) == ["new-tab-not-in-host"], out)


def protocol_no_log(root):
    protocol_ok(root)
    (root / "logs" / "stream.log").write_text("")
code, out, checks, _ = scenario_run("protocol", protocol_no_log, expect_build="100", cdhash=A_HASH)
expect("protocol_without_mismatch_line_fails", code == 1 and failing(checks)[0] == "mismatch-logged", out)


def protocol_host_lost(root):
    protocol_ok(root)
    rewrite_ps(root / "mismatch", [r for r in BASE_PS if " 601 " not in r[:12]] + [ps_row(710, 1, "S", "??", "/x/Batty Beta"), ps_row(720, 710, "Ss", "ttys009", "/bin/zsh")])
code, out, checks, _ = scenario_run("protocol", protocol_host_lost, expect_build="100", cdhash=A_HASH)
expect("protocol_lost_shell_fails_host_kept", code == 1 and failing(checks) == ["host-kept"], out)


def protocol_crash(root):
    protocol_ok(root)
    (root / "mismatch" / "ping.txt").write_text("failed\n")
code, out, checks, _ = scenario_run("protocol", protocol_crash, expect_build="100", cdhash=A_HASH)
expect("protocol_ping_failed_fails_no_crash", code == 1 and failing(checks) == ["no-crash"], out)


def protocol_runner_tabs(root, fresh):
    protocol_ok(root)
    lay = copy.deepcopy(LAYOUT)
    lay["windows"][0]["sessions"].append({"id": "S3", "title": "mm", "focusedPaneID": "P4",
        "layout": {"pane": {"_0": {"id": "P4", "isHidden": False, "activeTabID": "M1",
                                    "tabs": [{"id": "M1"}, {"id": "M2"}]}}}})
    (root / "mismatch" / "terminal-layout.json").write_text(json.dumps(lay))
    set_restore(root, f"2026-11-21 10:00:30.000 I  Batty Beta[800:1] [co.sstools.Batty.beta:HostRestore] restore: tabs={5 + fresh} attach=5 exited=0 fresh={fresh} placed={5 + fresh} helperSessions=5")


code, out, checks, _ = scenario_run("protocol", lambda r: protocol_runner_tabs(r, 2), expect_build="100", cdhash=A_HASH)
expect("protocol_runner_tabs_fresh_pass_recovered", code == 0 and all(c["passed"] for c in checks), out)
code, out, checks, _ = scenario_run("protocol", lambda r: protocol_runner_tabs(r, 1), expect_build="100", cdhash=A_HASH)
expect("protocol_runner_tabs_wrong_fresh_fails_recovered", code == 1 and failing(checks) == ["recovered/restore-attach"], out)


def protocol_baseline_fresh(root):
    protocol_ok(root)
    set_restore(root, "2026-11-21 10:00:30.000 I  Batty Beta[800:1] [co.sstools.Batty.beta:HostRestore] restore: tabs=7 attach=5 exited=0 fresh=2 placed=7 helperSessions=5")
code, out, checks, _ = scenario_run("protocol", protocol_baseline_fresh, expect_build="100", cdhash=A_HASH)
expect("protocol_fresh_without_runner_tabs_fails_recovered", code == 1 and failing(checks) == ["recovered/restore-attach"], out)


def exec_fail_ok(root):
    shutil.copytree(root / "baseline", root / "stuck")
    (root / "stuck" / "counter.txt").write_text("".join(f"{i}\n" for i in range(1, 9)))
    (root / "swap-time.txt").write_text("2026-11-21 10:00:01\n")
    (root / "recover-time.txt").write_text("2026-11-21 10:00:31\n")
    add_stream(root, [f"2026-11-21 10:00:{s:02d}.000 N  BattyHost[500:1] probe couldn't start (errno 13); retrying" for s in range(2, 31)]
               + ["2026-11-21 10:00:33.000 N  BattyHost[500:1] exec /x/BattyHost --resume 3 sessions=5 bytes=100",
                  "2026-11-21 10:00:33.500 N  BattyHost[500:1] resumed from handoff: sessions=5 version=1 previous=1"])
    set_restore(root, "2026-11-21 10:00:40.000 I  Batty Beta[800:1] restore: tabs=5 attach=5 exited=0 fresh=0")


code, out, checks, metrics = scenario_run("exec-fail", exec_fail_ok)
expect("exec_fail_passes_and_records_probe_rate", code == 0 and metrics["probe_attempts"] == 29 and metrics["refusal"] == "errno 13", out)


def exec_fail_early_exec(root):
    exec_fail_ok(root)
    add_stream(root, ["2026-11-21 10:00:10.000 N  BattyHost[500:1] exec /x/BattyHost --resume 3 sessions=5 bytes=100"])
code, out, checks, _ = scenario_run("exec-fail", exec_fail_early_exec)
expect("exec_fail_exec_before_chmod_fails", code == 1 and failing(checks) == ["no-exec-while-unexecutable"], out)


def exec_fail_no_resume(root):
    exec_fail_ok(root)
    (root / "logs" / "stream.log").write_text("2026-11-21 10:00:02.000 N  BattyHost[500:1] probe couldn't start (errno 13); retrying\n")
code, out, checks, _ = scenario_run("exec-fail", exec_fail_no_resume)
expect("exec_fail_no_resume_fails_recovered", code == 1 and failing(checks) == ["recovered"], out)


def exec_fail_host_replaced(root):
    exec_fail_ok(root)
    (root / "stuck" / "host.txt").write_text(f"pid=777\nCDHash={B_HASH}\n")
code, out, checks, _ = scenario_run("exec-fail", exec_fail_host_replaced)
expect("exec_fail_host_changed_fails_host_kept", code == 1 and failing(checks) == ["host-kept"], out)


KILLED = 520


def write_kill(root, sig, new_host):
    d = root / f"kill-{sig}"
    d.mkdir()
    (d / "before.txt").write_text(f"host={KILLED}\nshells=631 632\napp=800\n")
    (d / "time.txt").write_text("2026-11-21 10:01:00\n" if sig == "KILL" else "2026-11-21 10:02:00\n")
    (d / "terminal-layout.json").write_text(json.dumps(LAYOUT))
    (d / "ping.txt").write_text("ok secs=1\napp=800\n")
    rewrite_ps(d, [ps_row(1, 0, "Ss", "??", "/sbin/launchd"), ps_row(800, 1, "S", "??", "/x/Batty Beta")])
    rewrite_ps_name = d / "ps-fresh.txt"
    rewrite_ps_name.write_text("\n".join([ps_row(1, 0, "Ss", "??", "/sbin/launchd"),
                                          ps_row(new_host, 1, "Ss", "??", "/x/BattyHost"),
                                          ps_row(641, 800, "Ss", "ttys010", "/bin/zsh"),
                                          ps_row(642, new_host, "Ss", "ttys011", "/bin/zsh")]) + "\n")
    (d / "fresh.txt").write_text(f"host={new_host}\nk1=641\nk2=642\n")
    t = "10:01" if sig == "KILL" else "10:02"
    noticed = "connection lost (The terminal helper closed the connection.); connecting again for 5 terminals" if sig == "KILL" else "connection: unavailable(\"x\")"
    add_stream(root, [f"2026-11-21 {t}:01.000 N  Batty Beta[800:1] terminal helper {noticed}"]
               + [f"2026-11-21 {t}:01.100 E  Batty Beta[800:1] helper error for a terminal: Lost the terminal helper." for _ in range(5)])


def host_crash_ok(root):
    for f in ("exittabs", "exitpids"):
        for x in (root / f).iterdir():
            x.unlink()
    shutil.copytree(root / "after", root / "after-app")
    (root / "after-app" / "host.txt").write_text(f"pid={HOST}\nCDHash={A_HASH}\n")
    (root / "app-crash-time.txt").write_text("2026-11-21 10:00:20\n")
    write_kill(root, "KILL", 530)
    write_kill(root, "SEGV", 540)
    (root / "crashes").mkdir(exist_ok=True)
    (root / "crashes" / "BattyHost-2026-11-21-100201.ips").write_text("{}")


code, out, checks, metrics = scenario_run("host-crash", host_crash_ok, after="after-app", expect_build="100", cdhash=A_HASH)
expect("host_crash_passes", code == 0 and all(c["passed"] for c in checks) and metrics["KILL"]["k1_in_host"] is False, out)


def host_crash_orphan(root):
    host_crash_ok(root)
    rewrite_ps(root / "kill-KILL", [ps_row(1, 0, "Ss", "??", "/sbin/launchd"), ps_row(631, 1, "Ss", "ttys001", "/bin/zsh")])
code, out, checks, _ = scenario_run("host-crash", host_crash_orphan, after="after-app", expect_build="100", cdhash=A_HASH)
expect("host_kill_surviving_shell_fails_no_orphans", code == 1 and failing(checks) == ["kill/no-orphans"], out)


def host_crash_zombie(root):
    host_crash_ok(root)
    rewrite_ps(root / "kill-SEGV", [ps_row(1, 0, "Ss", "??", "/sbin/launchd"), ps_row(633, 800, "Z", "??", "<defunct>")])
code, out, checks, _ = scenario_run("host-crash", host_crash_zombie, after="after-app", expect_build="100", cdhash=A_HASH)
expect("host_kill_zombie_fails_no_zombies", code == 1 and failing(checks) == ["segv/no-zombies"], out)


def host_crash_hang(root):
    host_crash_ok(root)
    (root / "kill-KILL" / "ping.txt").write_text("failed\napp=800\n")
code, out, checks, _ = scenario_run("host-crash", host_crash_hang, after="after-app", expect_build="100", cdhash=A_HASH)
expect("host_kill_no_ping_fails_no_hang", code == 1 and failing(checks) == ["kill/no-hang"], out)


def host_crash_no_report(root):
    host_crash_ok(root)
    (root / "crashes" / "BattyHost-2026-11-21-100201.ips").unlink()
code, out, checks, _ = scenario_run("host-crash", host_crash_no_report, after="after-app", expect_build="100", cdhash=A_HASH)
expect("host_segv_without_report_fails_crash_report", code == 1 and failing(checks) == ["segv/crash-report"], out)


def host_crash_app_crashed(root):
    host_crash_ok(root)
    (root / "crashes" / "Batty Beta-2026-11-21-100030.ips").write_text("{}")
code, out, checks, _ = scenario_run("host-crash", host_crash_app_crashed, after="after-app", expect_build="100", cdhash=A_HASH)
expect("host_crash_app_report_fails_crashes", code == 1 and failing(checks) == ["crashes"], out)


def host_crash_tab_outside(root):
    host_crash_ok(root)
    (root / "kill-SEGV" / "fresh.txt").write_text("host=540\nk1=641\nk2=641\n")
code, out, checks, _ = scenario_run("host-crash", host_crash_tab_outside, after="after-app", expect_build="100", cdhash=A_HASH)
expect("host_kill_next_tab_outside_host_fails", code == 1 and failing(checks) == ["segv/next-tab-in-host"], out)


def host_crash_lost(n):
    def f(root):
        host_crash_ok(root)
        lines = (root / "logs" / "stream.log").read_text().splitlines()
        lost = [l for l in lines if "10:01:01.100" in l]
        keep = [l for l in lines if l not in lost] + lost[:n]
        (root / "logs" / "stream.log").write_text("\n".join(keep) + "\n")
    return f


code, out, checks, _ = scenario_run("host-crash", host_crash_lost(2), after="after-app", expect_build="100", cdhash=A_HASH)
expect("host_kill_lost_helper_for_shown_tabs_only_passes", code == 0 and all(c["passed"] for c in checks), out)
code, out, checks, _ = scenario_run("host-crash", host_crash_lost(0), after="after-app", expect_build="100", cdhash=A_HASH)
expect("host_kill_no_lost_helper_fails", code == 1 and failing(checks) == ["kill/lost-helper-logged"], out)


STALE = 530


def stale_host_ok(root):
    (root / "logs" / "stream.log").write_text("")
    for f in ("exittabs", "exitpids"):
        for x in (root / f).iterdir():
            x.unlink()
    (root / "stale-host.txt").write_text(f"pid={STALE}\npath=/Users/admin/sparkle/stale/BattyHost\n")
    (root / "stale-time.txt").write_text("2026-11-21 10:00:01\n")
    (root / "after" / "counter-final.txt").unlink()
    add_stream(root, [
        f"2026-11-21 10:00:20.000 E  Batty Beta[800:1] rejected helper pid={STALE} path=/Users/admin/sparkle/stale/BattyHost team=none cdhash=cc",
        f"2026-11-21 10:00:20.010 N  Batty Beta[800:1] replacing the terminal helper (rejected; peers {STALE}; x x1)",
        f"2026-11-21 10:00:21.000 N  Batty Beta[800:1] connected to helper pid={NEW_HOST} version=test"])
    set_restore(root, "2026-11-21 10:00:22.000 I  Batty Beta[800:1] restore: tabs=5 attach=0 exited=0 fresh=5")
    rewrite_ps(root / "after", DOWN_PS)
    (root / "after" / "host.txt").write_text(f"pid={NEW_HOST}\nCDHash={A_HASH}\n")


def stale_run(prep):
    return scenario_run("stale-host", prep, expect_build="100", cdhash=A_HASH)


code, out, checks, metrics = stale_run(stale_host_ok)
expect("stale_host_passes", code == 0 and all(c["passed"] for c in checks) and metrics["stale_pid"] == STALE, out)


def stale_host_not_replaced(root):
    stale_host_ok(root)
    lines = [l for l in (root / "logs" / "stream.log").read_text().splitlines() if "replacing the terminal helper" not in l]
    (root / "logs" / "stream.log").write_text("\n".join(lines) + "\n")
code, out, checks, _ = stale_run(stale_host_not_replaced)
expect("stale_host_no_replacement_line_fails", code == 1 and failing(checks) == ["replacement-logged"], out)


def stale_host_still_running(root):
    stale_host_ok(root)
    rewrite_ps(root / "after", DOWN_PS + [ps_row(STALE, 1, "Ss", "??", "/Users/admin/sparkle/stale/BattyHost")])
code, out, checks, _ = stale_run(stale_host_still_running)
expect("stale_host_still_running_fails_stale_gone", code == 1 and failing(checks) == ["stale-gone"], out)


def stale_host_copy_serves(root):
    stale_host_ok(root)
    rewrite_ps(root / "after", [ps_row(1, 0, "Ss", "??", "/sbin/launchd"),
                                ps_row(NEW_HOST, 1, "Ss", "??", "/Users/admin/sparkle/stale/BattyHost"),
                                ps_row(611, NEW_HOST, "Ss", "ttys003", "/bin/zsh")])
    (root / "after" / "host.txt").write_text(f"pid={NEW_HOST}\nCDHash=cccc\n")
code, out, checks, _ = stale_run(stale_host_copy_serves)
expect("stale_host_relaunched_copy_fails_new_host", code == 1 and failing(checks) == ["new-host"], out)


def stale_host_fell_back(root):
    stale_host_ok(root)
    add_stream(root, ["2026-11-21 10:00:23.000 N  Batty Beta[800:1] helper unavailable (x); tab=T1 mode=restore falls back to an in-process PTY"])
code, out, checks, _ = stale_run(stale_host_fell_back)
expect("stale_host_fallback_fails_fresh_in_new_host", code == 1 and failing(checks) == ["fresh-in-new-host"], out)


def stale_host_no_pid(root):
    stale_host_ok(root)
    (root / "stale-host.txt").write_text("path=/x\n")
code, out, _, _ = stale_run(stale_host_no_pid)
expect("stale_host_missing_pid_is_an_input_error", code == 2, out)


def load_ok(root):
    (root / "rss.csv").write_text("epoch,host_kb,app_kb\n1000,50000,200000\n1030,60000,200000\n1060,70000,210000\n")
    add_stream(root, ["2026-11-21 10:00:02.000 N  BattyHost[500:1] replacement detected cdhash=bb; probing",
                      "2026-11-21 10:00:03.250 N  BattyHost[500:1] exec /x/BattyHost --resume 3 sessions=45 bytes=80000000",
                      "2026-11-21 10:00:04.000 N  BattyHost[500:1] resumed from handoff: sessions=45 version=1 previous=1",
                      "2026-11-21 10:00:28.000 I  Batty Beta[800:1] launched",
                      "2026-11-21 10:00:30.000 I  Batty Beta[800:1] restore: tabs=5 attach=5 exited=0 fresh=0"])


code, out, checks, metrics = scenario_run("load", load_ok, mode="relaunch")
expect("load_passes_with_metrics", code == 0 and checks[-1]["name"] == "rss-bounded" and metrics["bytes"] == 80000000
       and metrics["export_ms"] == 1250 and metrics["exec_to_resume_ms"] == 750, out)
expect("load_restore_over_1s_is_warn_not_fail", code == 0 and "WARN restore_ms=" in out, out)


def load_rss_grew(root):
    load_ok(root)
    (root / "rss.csv").write_text("epoch,host_kb,app_kb\n1000,50000,1\n1060,250000,1\n")
code, out, checks, _ = scenario_run("load", load_rss_grew, mode="relaunch")
expect("load_rss_growth_fails_rss_bounded", code == 1 and failing(checks) == ["rss-bounded"], out)

code, out, _, _ = scenario_run("load", load_ok, mode="relaunch", extra=FROM)
expect("from_with_another_scenario_is_an_input_error", code == 2 and "--from-version" in out, out)

print(f"{cases} cases passed")
