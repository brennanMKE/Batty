# Less traffic for remote terminals

Status: proposal, to be reviewed for 1.8.0. Nothing here is approved or built.
Written 2026-12-28 from reading Batty at `015de00cb3`, Belfry 0.4.5 and PhotonHTTP 0.1.2.
Measurements are under way and will be added under "Measurements". Until then, statements
about effect are expectations.

## The question

Remote terminals work well on a fast local network. On hotel Wi-Fi or cellular, output can
arrive late and typing can feel slow. What can Batty and Belfry do about it?

## How it works today

- **Belfry relays raw output.** Each read from the terminal, up to 64 KiB, becomes one
  WebSocket message. Reads aren't merged and nothing is compressed.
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

- **Effect:** the largest on a bad link. The screen is current instead of seconds old. It also
  makes a reconnect and the first showing of a Tab fast.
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
- **To find out:** whether `libghostty-vt` can export and restore a complete state, and whether
  Belfry can use it on every system it supports.
- **Test:** play recorded output both ways and compare the final state. They must be equal.

### 2. Pause the output of hidden Panes

For a hidden Pane, Belfry sends only events: bells, notifications, titles, status and exit.
Batty catches up when the Pane is shown.

- **Effect:** large with many busy agents in the background. None with one visible terminal.
- **Effort:** medium, in both projects.
- **Risk:** medium alone, much lower after proposal 1.

| Risk | What it needs |
|---|---|
| Missed bells and notifications | Belfry finds them in the output, by the same rules as Batty |
| A wait when a Pane is shown | Proposal 1; otherwise up to 4 MiB must arrive first |
| Lost history when a hidden Pane prints more than Belfry keeps | The user decides whether that is acceptable |
| Features that read a hidden Tab's output | A list of every use, each with its replacement |
| Older versions on one side | Both sides agree on it; otherwise as today |

- **First step:** only on a slow connection, and only after a Pane has been hidden for a while.

### 3. Compress the output

- **Effect:** less data everywhere; how much depends on the program. It shortens a queue but
  doesn't remove it.
- **Effort:** small to medium.
- **Risk:** low.
- **PhotonHTTP** supports WebSocket compression (permessage-deflate) on the server since its
  first releases. Belfry doesn't turn it on. PhotonHTTP's own WebSocket client ignores it
  (its issue 0180). Belfry's client uses Apple's WebSocket, which as far as we know doesn't
  offer it; the measurements check that.
- **Preferred:** Belfry compresses the contents of its own messages, with a stream that is
  flushed for each message, when both sides support it. It then doesn't depend on the WebSocket
  library.
- **To decide:** off on a local network, or always on.
- **Security:** compressing secrets together with text that an attacker chooses can reveal them
  through the size of messages. This needs a look before it is used.

### 4. Merge small messages

Belfry collects output for 5 to 8 ms and sends it as one message. After typing it sends at once,
so that the echo stays fast. Frames that a program marks as one update (mode 2026) stay together.

- **Effect:** fewer messages, hardly fewer bytes of output. Probably the smallest gain.
- **Effort:** small, in Belfry.
- **Risk:** low, but it must not add delay on a local network.

## Suggested order

1. Skip ahead
2. Pause hidden Panes, starting with the careful first step
3. Compression, which is independent and can come at any time
4. Merging, only if the measurements show that the number of messages matters

The measurements can change this order. If output on a slow link turns out to be current enough,
the right answer is to change nothing.

## Rules for any of them

- No added delay on the same Mac or a local network.
- Off until both sides support it; an older Batty or Belfry works as today.
- No new question or control for the user without their approval.
- Terminal contents are never logged or committed, also not as test recordings.

## Measurements

To be added: bytes and messages per second for typical programs, size after compression, delay
of typed keys and age of the screen on two slow profiles, time to a usable screen after a
reconnect, and the share that hidden Tabs cause. Packet loss isn't simulated, because that would
change the network settings of the whole Mac.

## Questions for the review

1. Is this worth doing, given the measurements?
2. Which proposals, and in which order?
3. May a hidden Pane lose its oldest history when it prints more than Belfry keeps?
4. Should pausing apply on every connection or only on slow ones?
5. What may the server spend per terminal in memory and processor time?
