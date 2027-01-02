# Permission Prompts of Servers (Batty Beta)

This page is about Batty Beta. Batty doesn't have this yet.

When a program in a remote terminal needs a permission, macOS asks on the server's screen, where nobody may be. The terminal then waits. Batty can show such a prompt in the Bell Feed, so that you know why.

**Batty only tells you about a prompt. Nothing in Batty answers one.** To answer it, use the server's own screen.

## Turn it on

It is off until you turn it on, in Batty and on each server:

1. In Batty, open Settings → Advanced → Remote Terminals (Preview) and turn on **Show permission prompts of servers in the Bell Feed**. It applies to all Paired Servers.
2. On the server, run `belfry prompts on` in Terminal, or turn on **Tell clients when macOS asks for a permission** in Belfry's Settings. Only a person can do that, not an agent. `belfry prompts` shows whether it is on.
3. The server also needs the program `promptwatch`, in `/opt/homebrew/bin` or `/usr/local/bin`. It finds the prompts.

While the switch is on, Settings names each server where Belfry has this turned off or where `promptwatch` isn't installed.

The server must be a Mac whose Belfry supports this, and it must allow your Mac to create and control its own terminals. Batty hears of prompts only from servers where you have a Tab open or where a terminal that this Mac started is running.

## What you see

- **An entry in the Bell Feed.** If the server knows which terminal caused the prompt and you have that terminal open, the entry is on its Pane, and clicking it takes you there. Otherwise the entry has the server's name, and its text says what is known about where the prompt comes from.
- **A notification,** as soon as the details are known, and after about four seconds at the latest. Several prompts at once give one. If the prompt isn't on a Pane, or several come at once, the notification shows only while Batty is in the background.
- **After you visit the Tab,** the entry stays in the Bell Feed as read until the prompt is gone. If you close the Tab, the entry has the server's name instead, unless another Tab shows the same terminal.
- **When the prompt is gone,** its entry and its notification go too. **Clear Read** removes an entry that is read before that, and the same prompt doesn't come back.

A muted Session still lists the prompts of its terminals, as unread entries with the usual badges, but silently: no sound and no notification, also not when you unmute it later. Only if you open Batty again while the prompt still waits, an unmuted Session notifies you of it once. Its bells still add nothing.

## How far to trust the text

- macOS draws an ordinary alert in the same kind of window. If the server can't tell them apart, the text says that macOS *may be asking*.
- Names in quotation marks come from other programs. An app can call itself anything, so its name is marked *(not verified)*.
- The list can also have prompts that have nothing to do with your terminals, such as those of another app on the server.
- While the server can't be reached, its entries stay, even if somebody answers the prompt meanwhile.
