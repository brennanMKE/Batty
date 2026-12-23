# Bug hunt, 2026-12-22 to 2026-12-24

User, 2026-12-22: "I want to grind on this project along with Belfry to find and fix as many bugs as possible. Set up a plan to iterate and use unit tests the UI testing in VM to find and fix as many bugs as you can over the next 2 days." Ends 2026-12-24, about 21:30. Bugs only; no new features.

## The loop

Each round, until the time is up:

1. **Hunt.** Hunters each take one area below. They read the code, then try to break it with throwaway tests: random input, slow or missing peers, real PTYs, restarts, wrong order. A finding counts only with a failing test, a log or an exact path through the code.
2. **File.** One filer files every real finding, with its severity. Nothing is fixed without an issue.
3. **Fix.** Plan, implement, review, as in `issues/Issues.md`. The hunter's test becomes the regression test.
4. **Prove.** Full unit run per merge. UI tests in the VM: the whole suite at least once a day, and new UI tests for what the hunt finds. A failure there is a new finding.
5. **Ship.** Small 1.6.x releases, each with every test passed.

## Order of severity

1. Freezes, crashes, lost or altered input, lost data
2. Acting on the wrong Mac, Session, Tab or Project
3. Features that don't work, or fail without saying so
4. Wrong or cut-off layout and text
5. Unreliable tests, because they hide the others

## Areas

| # | Area | What to attack |
|---|---|---|
| 1 | Freezes | Everything that can wait on the main thread: clipboard, files on slow or cloud disks, processes, XPC, sockets, locks |
| 2 | Terminal input and output | Keys, paste, IME, mouse, resize, floods of output, BattyHost restart and update, Tab close with work waiting |
| 3 | Remote terminals | Drops, sleep, slow links, control moving, server restart, old and new Belfry, many Tabs |
| 4 | Saved data | Projects, iCloud, layout, names, Settings: damaged, missing, read-only, full disk, two apps, up- and downgrade |
| 5 | Sessions, Tabs, Panes, Windows | Move, close, restore, duplicate, several Windows, focus after each |
| 6 | Projects | Open, update, save, capture, local and on a server, missing folders, startup commands |
| 7 | CLI and MCP | Every verb with bad, missing and hostile input; app not running; several apps; exit codes |
| 8 | Bells, notifications, Reminders | Lost, doubled, wrong place, time changes, relaunch |
| 9 | Views and servers | Git Status, Process Status, Logs, System Metrics, dev servers: huge, empty, vanishing input |
| 10 | Layout | Every window and sheet at its smallest and largest size, with long names, errors, light and dark |
| 11 | Batty with Belfry | The real `BelfryServer` in tests, both directions, every way a connection can end |

First round: 1 to 4. Then 5 to 8, then 9 to 11, then again where most was found.

## Rules

- One VM at a time. No builds, tests or VM on cameron while another project has reserved it (2026-12-23, 00:00 to 04:00).
- At most four agents that build at once: the user works on this Mac.
- Hunters never touch the user's terminals, running apps, clipboard, files or Projects.
- Tests that prove a bug use fake or private stand-ins, and no sleeps.
- Low-value findings are filed and left; severity decides the order.

## Results

| Round | Findings filed | Fixed | Released in |
|---|---|---|---|
| 1 | 29 issues. Area 1, freezes: #1108 to #1110 (high), #1111 (medium), #1112 and #1113 (low). Area 3, remote terminals: #1114 (critical), #1115, #1116 and #1119 (high), #1117, #1118 and #1121 (medium), #1120 (low). Area 4, saved data: #1098 and #1099 (high), #1100 to #1104 (medium), #1105 (low). From #1095: #1106, #1107 and #1123 (medium). From planning #1099: #1122 (medium). From planning #1109: #1124 (medium) and #1125 (low). From planning #1102: #1126 (medium). Area 2 still running. | | |
| 2 | 40 issues; areas 5 to 8 are done. Area 7, CLI and MCP: #1127 to #1129 and #1138 to #1140 (high), #1141 to #1143 (medium). Area 5, Sessions, Tabs, Panes and Windows: #1144 and #1145 (high), #1146 to #1149, #1151 and #1152 (medium), #1150 and #1153 (low). From planning #1129 and #1138: #1154 and #1155 (medium). From planning #1151: #1156 (high). Area 8, bells, notifications and Reminders: #1157 to #1159 (high), #1160 to #1164 (medium). Area 6, Projects, 9 findings: #1165 to #1167 (high), #1168 and #1169 (medium), #1170 (low, three in one), and a wrong caption added to #1083. From Belfry's #0191: #1171 (medium). From planning #1165: #1172 (low). From planning #1166: #1173 (high). From planning #1158: #1174 (medium). | | |
| 3 | 57 issues; areas 2 and 9 to 11 are done. The input ones are proven except #1180 (see below); the tests of the others haven't run yet. Area 2, terminal input and output: #1175 (critical), #1176 and #1177 (high), #1178 to #1180 (medium), #1181 (low). Areas 9 and 10, views, servers and layout: #1182 to #1184 (high), #1187 (high, unproven), #1185, #1186 and #1188 (medium), #1189 and #1191 (medium, unproven), #1190, #1192 and #1193 (low; #1193 is two in one). From the review of #1128: #1194 (medium, proven). From the user, with a screenshot: #1195 (medium), which takes part b of #1193, and #1196 (medium), an orange Remote Terminals icon for terminals without a Tab. From Belfry's #0192: #1197 (high), after a Belfry pin. From the review of #1175: #1198 (high). From full unit runs: #1199 (medium, a test), #1200 (low) and #1202 (low, a test). From the review of #1195: #1203 (low). From the review of #1196: #1204 (medium). #0969 (medium, a test) looked into and moved to 1.6.7. From the review of #0976: #1205 (medium). From the review of #1166: #1206 (medium), and found while checking it: #1207 (high). From planning #1207: #1208 (high), and #1209 (medium), split from #1093. From #1200: #1210 (low; sockets left open by tests). From the review of #1108: #1213 (low). From the review of #1200: #1214 (low, a test). From a test that failed once: #1215 (medium). Part B of #1102 as an issue of its own: #1216 (medium, 1.6.8). From the review of #1150: #1217 (low). From the review of #1101: #1218 (low). From planning #1207: #1219 (low). From a frozen test run: #1220 (medium, the test runs). From #1108: #1221 (high, the test runs). From the review of #1116: #1222 (low). From the work on #1173: #1223 (medium). From the review of #1098: #1201 (low, proven). A wrong statement corrected in #1086. Area 11, Batty with Belfry, 10 findings, none run yet (tests on `hunt/belfry`): #1224 and #1225 (high), #1226 to #1229 (medium), #1230, #1231 (two in one) and #1232 (low), and one added to #0921. From planning #1224: #1233 (medium). Filed alongside, no finding of the hunt: #1234 and #1235 (features, 1.7.0). Belfry's own faults are left to Belfry. | | |

### Round 3, input: test results

Run on 2026-12-22, 23:05 to 23:14. Every test states the right behavior, so a failure proves the fault. The issues #1175 to #1181 still say "not proven yet"; this section is newer. The final tests and the logs are kept outside git in `build/checks/kept/hunt-round3/` (`HuntInputTests.swift`, `hunt-input-*.log`).

| Issue | Result | What the test saw |
|---|---|---|
| #1175 | Proven, both ways | "The terminal helper stopped answering." after the test's clock jumped an hour, and after a Tab held the queue for 20 s of that clock. The Mac didn't really sleep. |
| #1176 | Proven for buttons 2, 3 and 4 | Each sent the whole clipboard, two lines, as a bracketed paste. |
| #1177 | Proven, with a control | The program got `c3 61` instead of `61`. After `stty iutf8` the same test passes. |
| #1178 | Proven at the replay function | It returns only the full-screen program's bytes, without the build log before them. Not tried with a real restart. |
| #1179 | Proven | `q3 plan.pdf`, without its folder. |
| #1180 | Only read | No test; needs the check by hand. |
| #1181 | Proven, all three parts | No question with either setting, and three lines count as one. So the question is skipped, which the issue left open. |
