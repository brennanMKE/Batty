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

- One VM at a time. No builds, tests or VM during a reserved quiet time (2026-12-23, 00:00 to 04:00).
- At most four agents that build at once: the user works on this Mac.
- Hunters never touch the user's terminals, running apps, clipboard, files or Projects.
- Tests that prove a bug use fake or private stand-ins, and no sleeps.
- Low-value findings are filed and left; severity decides the order.

## Results

As of the end of the hunt, 2026-12-24, 21:30, `main` at d678416a23. An issue counts as fixed when its Status is `resolved`; the user hasn't closed any of them yet.

- **1.6.6**: published on 2026-12-24 at 17:08, from `release/1.6` at 1e5873112b (tag `v1.6.6`). Its fixes are in 1.6.7 too.
- **1.6.7**: in the branch `prep/1.6.7`. The candidate is 1517b22897, **being tested**, not released.
- **1.6.8**: only on `main`. (2026-12-26: 1.6.8 was then made from 1.6.7 with only #1240, #1241 and #1313. What this page counts for 1.6.8 is planned for 1.6.9; its changelog draft is `website/drafts/changelog-1.6.9.html`.)

| Round | Issues filed | Fixed, 1.6.6 | Fixed, 1.6.7 | Fixed, 1.6.8 | Not finished |
|---|---|---|---|---|---|
| 1 (#1098 to #1126) | 29 | 0 | 22 | 1 | 6 |
| 2 (#1127 to #1129, #1138 to #1174) | 40 | 1 | 19 | 9 | 11 |
| 3 (#1175 to #1210, #1213 to #1233) | 57 | 1 | 44 | 0 | 12 |
| After round 3 (#1234, #1235, #1237 to #1287, #1289 to #1292, #1294, #1295) | 59 | 0 | 19 | 12 | 28 |
| Together | 185 | 2 | 104 | 22 | 57 |

The last row but one isn't only the hunt: it also has features the user asked for and what turned up while fixing and testing. Twelve of its 28 unfinished issues are the two background and view Tab features (#1239 to #1250), which are for 1.7.0 or later. #1293 is only on its own branch and isn't counted.

Counting older issues as well, these were fixed since the release of 1.6.5, 151 in all:

| Day | 1.6.6 | 1.6.7 | 1.6.8 |
|---|---|---|---|
| 2026-12-22, evening | 10 | 10 | 0 |
| 2026-12-23 | 3 | 53 | 0 |
| 2026-12-24, to 13:15 | 0 | 49 | 13 |
| 2026-12-24, from 13:15 | 0 | 2 | 11 |
| Together | 13 | 114 | 24 |

Of the 114 for 1.6.7, 101 are bugs, 12 are features and 1 is a task (UI tests). They are counted by the code in the branch, not by the Target in the issue: #1234 and #1235 still say 1.7.0 there, and #1253 says 1.6.8. **Requests from programs in remote terminals are switched off in 1.6.7** (1e4517fe49) and come with 1.6.8. So the features of #1044, #1046 to #1048, #1050, #1051, #1234 and #1252 are in its code, but a user of 1.6.7 doesn't get them.

### What each round filed

**Round 1.** Area 1, freezes: #1108 to #1110 (high), #1111 (medium), #1112 and #1113 (low). Area 3, remote terminals: #1114 (critical), #1115, #1116 and #1119 (high), #1117, #1118 and #1121 (medium), #1120 (low). Area 4, saved data: #1098 and #1099 (high), #1100 to #1104 (medium), #1105 (low). From #1095: #1106, #1107 and #1123 (medium). From planning #1099: #1122 (medium). From planning #1109: #1124 (medium) and #1125 (low). From planning #1102: #1126 (medium). Area 2 was finished in round 3.

**Round 2.** Area 7, CLI and MCP: #1127 to #1129 and #1138 to #1140 (high), #1141 to #1143 (medium). Area 5, Sessions, Tabs, Panes and Windows: #1144 and #1145 (high), #1146 to #1149, #1151 and #1152 (medium), #1150 and #1153 (low). From planning #1129 and #1138: #1154 and #1155 (medium). From planning #1151: #1156 (high). Area 8, bells, notifications and Reminders: #1157 to #1159 (high), #1160 to #1164 (medium). Area 6, Projects, 9 findings: #1165 to #1167 (high), #1168 and #1169 (medium), #1170 (low, three in one), and a wrong caption added to #1083. From Belfry's #0191: #1171 (medium). From planning #1165: #1172 (low). From planning #1166: #1173 (high). From planning #1158: #1174 (medium).

**Round 3.** The input ones are proven except #1180 (see below). "Unproven" and "proven" are as of filing. Area 2, terminal input and output: #1175 (critical), #1176 and #1177 (high), #1178 to #1180 (medium), #1181 (low). Areas 9 and 10, views, servers and layout: #1182 to #1184 (high), #1187 (high, unproven), #1185, #1186 and #1188 (medium), #1189 and #1191 (medium, unproven), #1190, #1192 and #1193 (low; #1193 is two in one). From the review of #1128: #1194 (medium, proven). From the user, with a screenshot: #1195 (medium), which takes part b of #1193, and #1196 (medium), an orange Remote Terminals icon for terminals without a Tab. From Belfry's #0192: #1197 (high), after a Belfry pin. From the review of #1175: #1198 (high). From full unit runs: #1199 (medium, a test), #1200 (low) and #1202 (low, a test). From the review of #1195: #1203 (low). From the review of #1196: #1204 (medium). #0969 (medium, a test) looked into and moved to 1.6.7. From the review of #0976: #1205 (medium). From the review of #1166: #1206 (medium), and found while checking it: #1207 (high). From planning #1207: #1208 (high), and #1209 (medium), split from #1093. From #1200: #1210 (low; sockets left open by tests). From the review of #1108: #1213 (low). From the review of #1200: #1214 (low, a test). From a test that failed once: #1215 (medium). Part B of #1102 as an issue of its own: #1216 (medium, 1.6.8). From the review of #1150: #1217 (low). From the review of #1101: #1218 (low). From planning #1207: #1219 (low). From a frozen test run: #1220 (medium, the test runs). From #1108: #1221 (high, the test runs). From the review of #1116: #1222 (low). From the work on #1173: #1223 (medium). From the review of #1098: #1201 (low, proven). A wrong statement corrected in #1086. Area 11, Batty with Belfry, 10 findings, filed before their tests had run (tests on `hunt/belfry`): #1224 and #1225 (high), #1226 to #1229 (medium), #1230, #1231 (two in one) and #1232 (low), and one added to #0921. From planning #1224: #1233 (medium). Filed alongside, no finding of the hunt: #1234 and #1235 (features, 1.7.0). Belfry's own faults are left to Belfry.

### Round 3, input: test results

Run on 2026-12-22, 23:05 to 23:14. Every test states the right behavior, so a failure proves the fault. All of them but #1180 and the second step of #1176 are fixed since, for 1.6.7. The final tests and the logs are kept outside git in `build/checks/kept/hunt-round3/` (`HuntInputTests.swift`, `hunt-input-*.log`).

| Issue | Result | What the test saw |
|---|---|---|
| #1175 | Proven, both ways | "The terminal helper stopped answering." after the test's clock jumped an hour, and after a Tab held the queue for 20 s of that clock. The Mac didn't really sleep. |
| #1176 | Proven for buttons 2, 3 and 4 | Each sent the whole clipboard, two lines, as a bracketed paste. |
| #1177 | Proven, with a control | The program got `c3 61` instead of `61`. After `stty iutf8` the same test passes. |
| #1178 | Proven at the replay function | It returns only the full-screen program's bytes, without the build log before them. Not tried with a real restart. |
| #1179 | Proven | `q3 plan.pdf`, without its folder. |
| #1180 | Only read | No test; needs the check by hand. |
| #1181 | Proven, all three parts | No question with either setting, and three lines count as one. So the question is skipped, which the issue left open. |

## Days

### 2026-12-22, evening

For 1.6.6: #1030, #1065, #1067, #1087, #1090, #1092, #1094, #1095, #1097 and #1165. Part A of #1096 (Batty froze when it pasted from a slow clipboard) is in it too; the issue stays in progress for parts B and C.

For 1.6.7: the first four from the hunt, #1127, #1128, #1142 and #1143 (agent files and MCP input), and earlier work on requests from remote terminals: #1044, #1045, #1046, #1048, #1050 and #1075.

### 2026-12-23

No builds or tests from midnight to 04:00. After that the plans and code of the night were built, tested and reviewed. The tests themselves needed work first: a permission dialog left open froze whole unit runs, and a run could say PASSED although a test had recorded an issue. Both are fixed (#1220, #1221).

**For 1.6.6 (3):** the File menu's submenus closed by themselves (#0976), and two unreliable tests (#0969, #1199).

**In the state meant for 1.6.7 (53):**

- Terminals on this Mac: they survive sleep and a lost helper (#1175, #1198); no paste from wheel and side buttons, first step (#1176, still in progress, not counted); Backspace erases whole characters (#1177).
- Freezes and crashes: folders on a disk that doesn't answer (#1108, #1109), a served file that is rewritten (#1187), nested JSON (#1194).
- Remote terminals: #1114 to #1119, #1224 to #1226, #1253, #1256, #1260.
- Saved data and Projects: #1098 to #1102, #1104, #1166, #1167, #1173, #1206 to #1208. Of #1102 this is part A; part B is #1216.
- Panes, bells, views and servers: #1145, #1147, #1150, #1157, #1158, #1182, #1192, #1195, #1196, #1215.
- Requests from programs in remote terminals, and related features: #1047, #1051, #1053, #1234, #1235, #1238, #1252.
- Tests and `batty notify`: #1200, #1202, #1220, #1221, #1261.

**Only on `main` for 1.6.8:** none.

### 2026-12-24, to 13:15

The 1.6.7 list was finished at 07:36 (c22d488808). The first combined hunt found one more fault that had to be in it, #1278, so the cut moved to 2b395fa74d at 09:24. Everything after that, to 13:15, is for 1.6.8.

**In the state meant for 1.6.7 (49):**

- Terminals on this Mac: #1106, #1110, #1122, #1123, #1178, #1179, #1181, #1201, #1264, #1272.
- Remote terminals and views of a server: #1121, #1204, #1222, #1227, #1228, #1230, #1233, #1254, #1270, #1274, #1277, #1278. #1277 was a hang that the work on #1253 had brought in the day before.
- Projects and Sessions: #1124, #1136, #1168, #1172, #1209, #1217, #1218, #1223.
- Git Status and Logs: #1112, #1125, #1183 to #1186, #1188, #1189. What is left of #1185 is #1271.
- Bells, menus, palette and `batty`: #1146, #1149, #1160, #1161, #1164, #1205, #1213.
- Tests: #1237, #1259, #1275, #1276. #1275 was new that night: each full unit run left 286 processes behind.

**Only on `main` for 1.6.8 (13):**

- `batty` says what really happened: #1129, #1138, #1139, #1140, #1268.
- The highlighted Pane has the keyboard, and unread rows survive a restart: #1144, #1159, #1280.
- Remote Tabs and views come back by themselves: #1111, #1279, #1281, #1282, #1283.

### 2026-12-24, from 13:15

Batty 1.6.6 was published at 17:08. The 1.6.7 branch got the two diff fixes below, the version number, its changelog and Belfry 0.4.0, and requests from programs were switched off in it. The candidate, 1517b22897, was made at 17:28 and is being tested.

**In 1.6.7 (2):** diffs of files with Windows line ends have their lines and colors again (#1190), and Batty no longer crashes when it can't start `log` (#1191). Both are on `main` too.

**Only on `main` for 1.6.8 (11):**

- Freezes and crashes: a program that reads the clipboard never freezes Batty (#1096, part B; part A is in 1.6.6), and Update Project does nothing for a Session that has just closed (#1292).
- Bells: Tabs that haven't been opened yet, or are in a hidden Pane, still tell the user when an agent needs them (#1151, #1156), and two notifications at once both arrive (#1174).
- Remote Tabs: a Tab says within seconds that its server isn't answering (#0921), and says when the server no longer has this Mac paired (#1290). A New Remote Terminal survives a lost connection while it starts (#1291). The last two use what is new in Belfry 0.4.1. `main` was pinned to its candidate, 832de49, and is pinned to the release since #1296; the code is the same.
- Servers: the built-in web server no longer says "in use" for a port nobody uses (#1295).
- Tests and release: unit runs leave nothing in the temporary folder (#1287), and a website deploy stops when a file isn't readable by everyone (#1294).

**Filed and still open:** #1286 and #1289, both low. #1293, an update test that starts from a released version, is in progress on its own branch. It was already used for the 1.6.7 candidate (see "Test evidence").

## The two combined hunts

After the rounds, two hunts on 2026-12-24 looked for faults where several of the new fixes meet. Both only read the code, so a finding had no failing test when it was reported.

**First, at c22d488808 (the 1.6.7 state then), 4 findings:**

- A remote Tab that ended before anybody looked was missing after a relaunch, and Update Project then removed it from the Project. #1278, fixed for 1.6.7.
- The update from 1.6.6 can still end every terminal if the new helper takes more than 5 seconds to start, because 1.6.6's own helper decides. 1.6.7 can't prevent that; the changelog draft says that this update isn't protected yet (#1122).
- A remote Tab that is connecting when the network changes can wait up to a minute. #1279, fixed for 1.6.8.
- A new shell can keep a wrong size if its helper dies as it starts. Very rare, and the next resize puts it right. Not filed.

**Second, at 3c011d1048 (`main` with the first 1.6.8 work), 4 findings and one suspicion:**

- A server's views stayed on "Sign in" after the sign-in. #1282, fixed for 1.6.8.
- One failed token refresh signed the user out. #1283, fixed for 1.6.8.
- A `tailscale` that hangs after a wake left every server's views disconnected. Added to #1111 from round 1, fixed for 1.6.8.
- `batty server start` takes a server for finished when its line begins with a slow shell function. #1284, low, open.
- Not proven: four Command Palette rows may ask nothing. #1285, medium, open; it needs a UI test.

The first three of the second hunt are older faults. Their fixes aren't in the 1.6.7 candidate, so 1.6.7 ships with them.

## Test evidence

Unit tests, full runs. Three tests are skipped in each unless noted. Rows marked * ran on the reviewed branch, whose code is the same as the commit's.

| Commit | Tests passed | Failed | Run |
|---|---|---|---|
| 1.6.6, 1e5873112b | 10,648 | 0 | 20261223-053114-25682 |
| `main`, 6142babbff | 11,788 | 0 | 20261223-151743-41638 |
| `main`, 0ead77f8e9 | 11,943 | 0 | 20261223-154901-5882 |
| 1.6.7 cut, 2b395fa74d * | 13,458 | 0 | 20261224-091809-53298 |
| `main`, 87810d2cb2 * | 13,718 | 0 | 20261224-131119-59164 |
| 1.6.7 branch, 8d445171c7 | 13,476 | 0 | 20261224-163200-28239 |
| 1.6.7 candidate, 1517b22897 | 13,476 | 0 | 20261224-174857-47264 |
| `main`, 0b9ccaed80 * | 13,889 | 0 | 20261224-182911-61964 |
| `main`, 0ef8068f3e * | 13,902 | 0 | 20261224-193845-97944 |
| `main`, 34e5854a3d * | 13,934 | 0 | 20261224-194928-73792 |
| `main`, d678416a23 * | 13,973 | 0 | 20261224-204508-32239 |

Two full runs on the 1.6.7 branch failed before these (20261224-154814-2133 and 20261224-160406-67495), while requests from programs were being switched off. On `main`, 20261224-175428-92029 failed in one test, `stopThenResumeRebindsTheSameFixedPortAndServes()`; the next full run passed (20261224-181912-23313, 13,828 tests).

UI tests in the VM. The larger runs:

| What | Tests | Failed | Skipped | Runs |
|---|---|---|---|---|
| 1.6.6, whole suite, 8 parts | 452 | 0 | 4 | 20261223-052901-15339 to 20261223-080850-75589 |
| `main` on 2026-12-23, whole suite, 8 parts | 464 | 0 | 5 | 20261223-091104-4994 to 20261223-120133-83423 |
| `main` at d7330b5fd8, whole suite, 7 parts | 493 | 0 | 5 | 20261224-005542-28753 to 20261224-040707-21700 |
| `main` at ca7b910c88, chosen classes | 100 | 0 | 1 | 20261224-051718-88448 |
| fbf7081d68 with #1205, chosen classes | 92 | 0 | 0 | 20261224-064055-87471 |
| `main` at c22d488808, chosen classes | 23 | 0 | 0 | 20261224-081936-25459 |
| 1.6.7 cut, 2b395fa74d, Projects and saved terminals | 68 | 0 | 0 | 20261224-094049-8263 |
| `main` at 4825bf8bd4, CLI classes | 67 | 2 | 0 | 20261224-101633-74822 |
| #1129 part B, the class with those two | 13 | 0 | 0 | 20261224-112732-78786 |
| #1144, first run | 57 | 1 | 0 | 20261224-091242-40098 |
| #1144, after the fix, 4 classes | 22 | 0 | 0 | 20261224-094756-37996 |
| #1280, 4 classes | 20 | 0 | 0 | 20261224-104811-18650 |
| #1268, first run | 67 | 0 | 0 | 20261224-123021-73744 |
| #1268, after the review | 7 | 0 | 0 | 20261224-124259-91714 |
| #1096 part B, a9377c37c2 | 11 | 0 | 0 | 20261224-152903-39351 |
| #1096 part B, cabb11128c | 13 | 0 | 0 | 20261224-154028-70805 |
| 1.6.7 branch, 8d445171c7, chosen classes | 71 | 0 | 4 | 20261224-164532-8327 |
| 1.6.7 candidate, 1517b22897, 4 parts so far | 288 | 0 | 18 | 20261224-192959-40111, 20261224-194512-50615, 20261224-200904-6940, 20261224-204407-24342 |

Batty 1.6.7 (1517b22897, build 202612250332) passed every check and was released on December 25: 13,476 unit tests, 509 UI tests (19 skipped), the update scenarios, the loop with Belfry 0.4.0 to 0.4.3, and the Release archive. Of the skipped tests, at least 12 are about requests from programs, which 1.6.7 doesn't take.

The remote loop, Batty Beta with a throwaway Belfry server. Up to a37b3b92cb, each run on the Mac has one known failure, #0921. **`main` now passes 23 of 23 scenarios with Belfry's 0.4.1 candidate, with no known failure left.** The 12 that don't run on the Mac need the VM: 7 need its stand-in server and 5 need a click.

| Commit | Scenarios passed | Not run | Run |
|---|---|---|---|
| 572ff35b90, in the VM | 7 | 13 | 20261223-144520-63251 |
| c9febeae9b | 8 | 14 | beta-20261223-170727-48841 |
| b217c6c23f | 21 | 12 | beta-20261223-215026-72407 |
| 003c879444, Beta branch | 21 | 12 | beta-20261223-231344-65354 |
| ddcf793022, Beta branch | 21 | 12 | beta-20261224-073450-56539 |
| c22d488808 | 21 | 12 | beta-20261224-074937-79387 |
| 1.6.7 cut, 2b395fa74d | 21 | 12 | beta-20261224-092724-88019 |
| 3c011d1048 | 22 | 12 | beta-20261224-114714-24104 |
| 87810d2cb2 | 22 | 12 | beta-20261224-131711-75186 |
| a37b3b92cb | 22 | 12 | beta-20261224-180306-76287 |
| 0b9ccaed80, Belfry 0.4.0 | 23 | 12 | beta-20261224-185307-73901 |
| 0b9ccaed80, Belfry 0.4.1 candidate | 23 | 12 | beta-20261224-191948-77408 |
| 34e5854a3d, Belfry 0.4.1 candidate | 23 | 12 | beta-20261224-195808-39506 |
| d678416a23, Belfry 0.4.1 candidate | 23 | 12 | beta-20261224-205027-72321 |
| 1.6.7 candidate, 1517b22897, Belfry 0.4.1 candidate | 11 of 13 | 20 | beta-20261224-190753-86848 |

The run on the 1.6.7 candidate ended as failed, with three checks in two scenarios. `create` expects that Batty takes requests from programs, which 1.6.7 doesn't. `unshown` expects a bell and a notification from a Tab that hasn't been shown, which is #1156, fixed for 1.6.8. It also has the known failure #0921.

App updates in the VM, at c22d488808: update by relaunch, update on quit, a failed start and a helper crash passed (20261224-080415-94678), and so did the downgrade (20261224-081537-12842). On the 1.6.7 candidate, 1517b22897, these passed: the update from 1.6.5 (20261224-182919-62839) and from 1.6.6 (20261224-183414-93771), each by relaunch and on quit, and the downgrade (20261224-192815-29306). The failed start and the helper crash have no result on it yet. The stale helper scenario can't pass yet (20261223-225443-97342); the test runner is at fault, #0973.

## Still open for 1.6.x

107 issues whose Target names a 1.6 release: none critical, 20 high, 46 medium, 33 low, and 8 older ones without a priority. 46 of them are #1098 or later, so filed during the hunt. "Planned" means that the issue has a `## Plan`.

### High (20)

- #0987 Umbrella: what `batty` and MCP do in a remote terminal. Not planned.
- #0989 Test: layout verbs from a remote terminal act on the server's Batty. Not planned.
- #0991 Test: notify, bells, Reminders and mute from a remote terminal. Not planned.
- #0993 Test: a command that needs input opens where the user can't see it. Not planned.
- #1005 A Project on a server can't be detached on one Mac and attached on another. Not planned.
- #1021 Projects kept on a server can't be listed, opened or edited. Not planned.
- #1022 No action ends all terminals of a remote Project. Planned.
- #1023 Reopening a changed remote Project can attach a Tab to the wrong terminal. Planned.
- #1025 Nothing on a Linux server can list, change or start its Projects. Not planned.
- #1033 No single definition of opening, closing and ending a remote Project. Not planned.
- #1035 `batty` in a remote terminal can't reach the Batty the user looks at. Not planned.
- #1055 A file dropped on a remote Tab pastes this Mac's path. Planned.
- #1084 An agent's message is lost while no Batty is connected. Planned.
- #1132 A running Project's Tabs return only for terminals this Mac made. Not planned.
- #1133 The menus have no Detach Project or Attach. Not planned.
- #1134 Changes to a running Project's Panes and Tabs aren't saved on the server. Not planned.
- #1135 Ended Tabs and a server restart look the same. Not planned.
- #1176 Wheel and side buttons paste; step 1 is in 1.6.7, step 2 is for 1.6.8. Planned, in progress.
- #1197 Batty doesn't use what Belfry now sends on a reattach. Not planned.
- #1251 The automated loop with a Belfry server; most parts are in use. Planned, in progress.

### Medium (46)

- #0781 Commands typed in a shell close without a question. Not planned.
- #0964 Two background image unit tests fail now and then. Not planned.
- #0966 Animate a Session's move into the top 5. Not planned.
- #0967 Separator under the 5th Session. Not planned.
- #0973 The update runner's stale helper scenario can't pass. Not planned.
- #0974 Text can't be copied out of Codex in a remote Tab. Not planned.
- #0980 Four socket tests fail now and then. Not planned.
- #0981 Settings can't install or update the `belfry` CLI. Not planned.
- #0985 The release guide still runs UI tests on the host. Not planned.
- #0986 An agent in a remote terminal can't open a Pane on the user's Mac. Not planned.
- #0990 Test: status views from a remote terminal show the server's data. Not planned.
- #0992 Test: dev servers started from a remote terminal. Not planned.
- #0998 Batty doesn't follow Belfry's compatibility rule yet. Not planned.
- #0999 A DMG can be published with the wrong file permissions. Not planned.
- #1002 Opening something here or on a server takes different menus and names. Not planned.
- #1008 Bells from while Batty wasn't running are dropped. Planned.
- #1014 Two UI tests fail in long VM runs because of earlier tests. Not planned.
- #1024 The Open Project picker has no keyboard shortcut. Not planned.
- #1032 After Tabs are reordered, one can take another's background image. Planned.
- #1034 A Project opened on the server's own Mac can't be continued elsewhere. Not planned.
- #1049 A status view asked for from a remote terminal opens on the server. Planned.
- #1052 MCP tools in a remote terminal don't follow what is possible there. Planned.
- #1054 Help and docs don't state the rule for `batty` in a remote terminal. Planned.
- #1069 The question about a link takes the keyboard while the user types. Planned.
- #1085 Names, colors and Reminders of a remote Session stay on one Mac. Not planned.
- #1088 Inside tmux, screen or ssh, `batty` can take the wrong Mac. Planned.
- #1091 A Reminder's text doesn't say that a remote program set it. Planned.
- #1093 Update Project drops the subfolder of a Git Status Pane. Planned.
- #1103 An older Batty removes settings that a newer one saved. Planned.
- #1107 Several large pastes at once can drop every remote Tab. Planned.
- #1126 A Shared Project's edit that lost a race is never published again. Not planned.
- #1130 The gateway can't ask a server about running Projects. Planned.
- #1131 Batty can't describe a Project to Belfry. Planned.
- #1141 With `--wait`, a `!` in double quotes changes the command. Planned.
- #1148 The Window stays open and empty when the last Session ends under a sheet. Planned.
- #1152 A cancelled Pane drag can block clicks for up to 30 seconds. Planned.
- #1154 `batty server start` reports the new folder but runs in the old one. Planned.
- #1155 A server can go on after its Tab is closed, unlisted. Planned.
- #1162 Nothing says that notifications are off for Batty. Planned.
- #1163 Bells may be dropped while the screen is locked. Not planned.
- #1169 Some Pane layouts reopen from a Project with other sizes or places. Planned.
- #1171 Nothing tells the user that a server refused a paste. Planned.
- #1180 Option keeps the old keyboard layout's meaning in used Tabs. Planned.
- #1216 Two Macs can stay different after edits at nearly the same time. Planned.
- #1229 Remote Tabs stop instead of observing when only observing is allowed. Not planned.
- #1285 Four Command Palette rows may ask nothing. Not planned.

### Low (33)

- #0760 `pane_state` can't tell that a command waits for input. Not planned.
- #0774 Agent improvements from the 1.5.0 field test. Not planned.
- #0926 A shell that exits very early leaves its Tab open. Not planned.
- #0994 Test: Projects verbs from a remote terminal. Not planned.
- #0997 Test: `batty remote` inside a remote terminal. Not planned.
- #1026 The "Read-only" callout is cut off by the Tab bar. Planned.
- #1077 End-to-end tests fail after a stall of more than 5 seconds. Not planned.
- #1080 The website hold check's self-test fails while a draft waits. Not planned.
- #1081 `project edit --from-session` can store other folders without saying so. Planned.
- #1083 A tooltip in the Project Editor is wrong about Pane sizes. Planned.
- #1086 A copied image or file can't be pasted into a remote program. Planned.
- #1089 A question on the server's own screen looks like a hanging command. Planned.
- #1105 One bad entry makes Batty forget every remembered Session name. Planned.
- #1113 Process Status may freeze Batty on a disk that doesn't answer. Planned.
- #1120 An observing Tab names the wrong controller. Planned.
- #1137 Another Mac can't tell whether a remote Tab was closed on purpose. Not planned.
- #1153 A click on the selected Session leaves the keyboard in the Sidebar. Planned.
- #1170 Three small Project faults. Planned.
- #1193 Hints that name the wrong place in Settings, and needless requests to dev servers. Planned.
- #1203 The PID is hidden in a narrow System Metrics Pane. Not planned.
- #1210 About 220 sockets are open at the end of a unit run; Target 1.6.7, but not in its branch. Not planned.
- #1214 A test in a child process has no time limit; Target 1.6.7, but not in its branch. Not planned.
- #1219 `batty project open` doesn't say that a startup command wasn't run. Not planned.
- #1231 Batty goes by a server's old details after its update. Not planned.
- #1232 Load Earlier Records finds nothing when the server's clock is behind. Not planned.
- #1255 A background picture downloads without progress or Cancel. Not planned.
- #1258 Process Status waits forever for a Tab that was closed early. Not planned.
- #1269 Gateway tests fail together after a stall of more than 10 seconds. Not planned.
- #1271 Changes in ignored folders still make Git Status scan. Not planned.
- #1273 An old sign-in page is shown again and again. Not planned.
- #1284 `batty server start` and a slow shell function. Not planned.
- #1286 No diff for a local file whose text isn't UTF-8. Not planned.
- #1289 Batty can crash when a slow clipboard arrives just as another paste is read; Target "1.6.8 or later". Not planned.

### No priority set (8)

- #0726 No test plan for some cases of Keep terminals running; Target 1.6.0. Planned.
- #0738 Codex gets no brief about Batty at its start. Not planned.
- #0800 A Settings UI test depends on the order of tests. Not planned.
- #0841 No "Scripting Batty" documentation. Not planned.
- #0850 One busy remote Tab can stall others. Not planned.
- #0856 No keyboard bar for New Remote Terminal. Not planned.
- #0920 Waiting remote Tabs don't react to Tailscale or Bonjour changes. Not planned.
- #0956 Sessions often get no symbol from Apple Intelligence. Not planned.

Not counted, because their Target isn't a 1.6 release: #1239 to #1250 (1.7.0 or later), #1257 (low, after #1253), #1262 (medium, 1.7.0), #1263 (low, 1.7.0), #1265 (low), #1266 (low) and #1267 (medium). #1293 (high, 1.6.8) isn't counted either: its issue file is only on its branch.
