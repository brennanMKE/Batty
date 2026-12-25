# Visual Debugging

Two scripts at the repo root let you look at the Beta build without opening Xcode.

## Scripts

### `build.sh`

`./build.sh run` builds the `Batty (Beta)` scheme and opens the built `Batty Beta.app`. It selects the Beta variant itself. It ignores further arguments, so nothing can be chained after `run`. For other actions, see the comment at the top of `build.sh`.

No action quits the app. Quit it yourself with ⌘Q. With **Confirm quit when terminals are open** on in Settings, which is the default, it asks first when open terminals would close, or when terminals are open and pending Reminders would be cancelled. Terminals that Keep terminals running keeps, and remote ones that keep running on their server, don't count as closing.

### `screenshot.sh`

Captures a `Batty Beta` window to a timestamped PNG in `screenshots/` and prints its path. It uses the `windows` utility (`~/bin/windows`), which lists the open windows, one a line, with the window ID first. `screenshot.sh` takes the first line with `co.sstools.Batty.beta` and passes its window ID to `screencapture -l`.

The installed Batty Beta has the same bundle ID as the built one. When both run, the picture can be of either.

Git ignores `screenshots/`.

## Typical workflow

```sh
./build.sh run        # build and open
./screenshot.sh       # capture what you want to look at, as often as you like
```

To see a code change, quit Batty Beta with ⌘Q, then run `./build.sh run` again.

## Prerequisites

- `windows` must be on `$PATH`. It is a local utility, not part of this repo.
- The app that runs the script, for example Terminal, needs Screen Recording permission in **System Settings → Privacy & Security → Screen Recording**.
