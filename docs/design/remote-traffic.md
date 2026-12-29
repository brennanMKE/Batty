# Less traffic for remote terminals

Status: proposal, to be reviewed for 1.8.0. Nothing here is approved or built.
Written 2026-12-28 from reading Batty at `015de00cb3`, Belfry 0.4.5 and PhotonHTTP 0.1.2.
Measured the same evening; see "Measurements". They changed the suggested order.

## The question

Remote terminals work well on a fast local network. On hotel Wi-Fi or cellular, output can
arrive late and typing can feel slow. What can Batty and Belfry do about it?

## How it works today

- **Belfry relays raw output.** Each read from the terminal becomes one WebSocket message; on
  macOS a read never gave more than 1 KiB. Reads aren't merged and nothing is compressed.
- **Belfry doesn't track the screen.** It finds the title in the output and keeps the newest
  4 MiB of each terminal's output for replay.
- **A slow viewer has a queue** of at most 4 MiB or 4,096 messages (`FrameOutlet`). When it is
  full, Belfry ends that viewer's stream, and Batty reconnects and asks for what it missed.
  The code cuts off the viewer instead of making the program wait.
- **Hidden Panes cost the same as visible ones.** Batty keeps the stream of a hidden Tab open
  and reads everything, to find bells and notifications and to follow the terminal's modes.

### What that means on a slow link

What the user sees can be as old as the queue is long. A full 4 MiB queue takes about 7 seconds
at 5 Mbps and about 34 seconds at 1 Mbps, and other terminals on the same link make it longer.
A full replay after a reconnect takes as long.

## Proposals

### 1. Skip ahead when a viewer falls behind

Belfry follows each terminal's screen. When a viewer's queue passes a limit, Belfry drops the
queue, sends the current screen, and goes on with raw output from exactly that point. Fast
viewers keep getting raw output.

- **Effect:** a current screen after about one round trip. With compression it mainly helps after
  very large text output on cellular, where catching up still takes 8 to 25 seconds.
- **Effort:** large, mostly in Belfry. Batty needs to take a snapshot in place of a replay.
- **Risk:** high. The snapshot must bring back everything exactly:
  - text, colors, cursor, alternate screen, and keyboard, mouse and paste modes
  - scrollback that was skipped, fetched afterwards or on demand
  - images
  - viewers with different sizes, and a resize in between
- **Must not be lost or repeated:** bells, notifications, titles and clipboard writes in the
  output that was dropped.
- **Only one side may answer** a program's questions to the terminal.
- **Cost on the server:** memory and processor time for each terminal.
- **To find out:** where the terminal emulator comes from. Belfry has none, and the libghostty
  build that Batty pins has no snapshot functions that we could find.
- **Test:** play recorded output both ways and compare the final state. They must be equal.

### 2. Pause the output of hidden Panes

For a hidden Pane, Belfry sends only events: bells, notifications, titles, status and exit.
Batty catches up when the Pane is shown.

- **Effect:** large without compression, small with it.
- **Effort:** medium, in both projects.
- **Risk:** medium to high. What is missing fails silently: a missed bell, or a wait that never
  ends.

| Risk | What it needs |
|---|---|
| Missed bells and notifications | Belfry finds them in the output, by the same rules as Batty |
| A wait when a Pane is shown | Proposal 1; otherwise up to 4 MiB must arrive first |
| Lost history when a hidden Pane prints more than Belfry keeps | The user decides whether that is acceptable |
| `pane wait` and `--wait` | They read the exit report in the output; never pause during a wait, or Belfry reports it |
| `pane output` | It reads Batty's copy; it would have to ask Belfry |
| Programs that ask the terminal a question, and clipboard writes | Nobody answers while the output is paused |
| Older versions on one side | Both sides agree on it; otherwise as today |

- **First step:** only on a slow connection, and only after a Pane has been hidden for a while.

### 3. Compress the output

- **Effect:** large. Output shrinks to between 2% and 36% of its size. With three busy hidden
  Tabs on the weak cellular profile, typing went from 541 ms to 167 ms (median).
- **Effort:** small. PhotonHTTP's server supports WebSocket compression (permessage-deflate),
  and Apple's WebSocket, which Batty's side uses, already offers it (seen on macOS 27.0).
  Belfry only has to turn it on. Batty needs no change, and an older Batty profits as well.
- **Risk:** low. It costs about 256 KiB of memory for each stream. The same setting covers the
  browser page and the data connections.
- **Security:** compressing secrets together with text that an attacker chooses can reveal them
  through the size of messages. The risk is low here, but Belfry should review it first.
- **Compressing inside Belfry's own messages** isn't needed. It saves about as much, and needs a
  protocol change and a decoder in every client.

### 4. Merge small messages

Belfry collects output for 5 to 8 ms and sends it as one message. After typing it sends at once,
so that the echo stays fast. Frames that a program marks as one update (mode 2026) stay together.

- **Effect:** small. Merging for 8 ms saved about 4% of the bytes for most programs.
- **Effort:** small, in Belfry.
- **Risk:** low, but it must not add delay on a local network.

## Faults found on the way

1. **A slow connection that works is cut off (Belfry and PhotonHTTP).** The server sends a ping
   after 20 seconds without data from the viewer and ends the stream 10 seconds later. The ping
   waits behind the output that is still being sent. At 1 Mbps the stream was cut at the end of
   a full 4 MiB replay in all 3 runs. At 0.5 Mbps 4 of 5 replays never finished, and the viewer
   noticed nothing for more than a minute. That last part may come from the test's own relay.
   Belfry issue 0274 has the server's side. Batty can avoid the cut by sending pings during the
   replay as well (#1353).
2. **The reason for a cut can get lost,** so the viewer sees a plain disconnect.
3. **After a cut** the viewer first gets the old queue and then up to 4 MiB again.
4. **Batty's gateway holds output without a limit** when the app is slow. Read in the code only.

## Suggested order

1. **Turn on compression** (Belfry, small)
2. **Fix the cut-off**, so that data still being sent counts as a sign of life (PhotonHTTP and
   Belfry, small to medium)
3. **Notice a stream that goes quiet during its replay** and reconnect (Batty, small)
4. **Measure again.** Only then decide about skipping ahead (large) and pausing hidden Panes
   (medium), if they are still worth it.

Merging small messages isn't worth doing.

## Rules for any of them

- No added delay on the same Mac or a local network.
- Off until both sides support it; an older Batty or Belfry works as today.
- No new question or control for the user without their approval.
- Terminal contents are never logged or committed, also not as test recordings.

## Measurements

2026-12-28, terminals of 200x50, a throwaway Belfry 0.4.5 and recorded output sent through a
relay that limits speed and adds delay. "Redraw" and "spinner" are made-up programs that imitate
a full-screen agent. The sizes after compression are for permessage-deflate's method, level 6,
flushed for each message.

| Program | Average bytes/s | Messages/s | After compression |
|---|---|---|---|
| Shell, typing | 322 | 7 | 34% |
| Spinner line | 1,056 | 10 | 11% |
| `top` | 7,117 | 7 | 34% |
| `btop` | 18,097 | 19 | 13% |
| Verbose build | 14,633 | 25 | 12% |
| Full redraw, 10 a second | 49,080 | 52 | 2% |
| `cat` of a large text | 7.4 million | 7,295 | 25% |

Typing and age of the screen, with `btop` visible. Hotel is 5 Mbps and 80 ms, cellular 1 Mbps
and 150 ms. Each cell: median / 95th percentile from key to echo, then 95th percentile of the
screen's age, in ms.

| Link and hidden Tabs | Today | Compressed |
|---|---|---|
| Hotel, none | 97 / 130, 44 | not measured |
| Hotel, 10 redraw | 131 / 181, 97 | 91 / 99, 36 |
| Cellular, none | 167 / 320, 298 | 167 / 186, 77 |
| Cellular, 3 redraw | 541 / 1,457, 1,377 | 167 / 184, 75 |
| Cellular, 3 redraw, paused | 160 / 381, 291 | not measured |
| Cellular, 5 `btop` | 1,108 / 2,250, 2,017 | 167 / 326, 222 |

Seconds until the screen is usable after a reconnect with a full 4 MiB to catch up:

| Output | Hotel, today | Hotel, compressed | Cellular, today | Cellular, compressed |
|---|---|---|---|---|
| Large text | 7.4 | 1.8 | 36.5 | 8.4 |
| Redraw | 7.4 | 0.3 | 57 | 0.8 |

On a local network the echo took 1 ms.

**Not measured:** Claude Code itself (it asked a question at its start that only the user should
answer), packet loss, a real Tailscale connection, Batty's own drawing, and other macOS versions.
The Mac was in use, so single values can be off.

## Questions for the review

1. Turn on compression and fix the cut-off? Both are Belfry work and could come before 1.8.0.
2. Are skipping ahead and pausing hidden Panes still worth it after that?
3. May a hidden Pane lose its oldest history when it prints more than Belfry keeps?
4. Should pausing apply on every connection or only on slow ones?
5. What may the server spend per terminal in memory and processor time?
