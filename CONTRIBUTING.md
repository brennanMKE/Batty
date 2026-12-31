# Contributing

Thanks for your interest in Batty. Bug reports, ideas and pull requests are all welcome.

## Create an issue

Search the open and closed [issues](https://github.com/brennanMKE/Batty/issues) first, in case it has already come up. Then open the **Issues** tab and select **New issue**. For Remote Terminals, use the **Remote Terminals preview feedback** form there.

**For a bug**, include:

- what you did, as steps someone else can repeat
- what you expected, and what happened instead
- your Batty version, from **Batty › About Batty**, and whether it is Batty or Batty Beta
- your macOS version, and whether the Mac has Apple Silicon or Intel
- the shell or agent running in the terminal, if it matters (for example zsh, `claude` or `codex`)
- whether **Keep terminals running** is on in Settings, if terminals ended or didn't come back
- for Remote Terminals, the Belfry version on the other computer and how the two connect (same network or Tailscale)
- any error message or log, pasted as text, and a screenshot if it helps. Batty logs to Console.app under the subsystem `co.sstools.Batty` (`co.sstools.Batty.beta` for Batty Beta)

Issues are public. Remove passwords, tokens, pairing codes, key pins, host names and terminal output that may hold secrets before you post anything.

**For an idea**, describe the problem you want to solve before the solution you have in mind. Batty aims to stay simple on day one, so new features are usually optional and turned on in Settings.

**For a security problem**, don't open a public issue with the details. Open an issue that only asks for a private way to get in touch.

## Submit a pull request

For anything larger than a small fix, open an issue first so we can agree on the approach before you spend time on it.

1. Fork the repository and create a branch from `main`.
2. Make your change. Keep it to one idea, and match the style of the code around it. [AGENTS.md](AGENTS.md) has the code conventions and the architecture rules for terminals, focus and SwiftUI state.
3. Build and test it:
   ```bash
   ./build.sh          # builds Batty Beta
   ./build.sh unit     # runs the BattyKit unit tests
   ```
   Add a unit test in `BattyKit/Tests/BattyKitTests/` when you change behavior. Tests must not wait for time to pass (no sleeps); see "Asynchronous tests" in [AGENTS.md](AGENTS.md).
4. Don't run the UI tests (`BattyUITests`) on your own Mac. They can take control of every app that's running, including a Batty you're using, and end its terminals. The maintainer runs them in a virtual machine.
5. A build may change `Batty.xcodeproj/project.pbxproj` or the `.xcscheme` files. Leave those changes out of your commit.
6. Push the branch to your fork and open a pull request against `main`. Fixes for a released version also go to `main` first.
7. In the description, say what changed and why, how you tested it, and link the issue (`Fixes #123`). Add a screenshot for anything visible.

If you used an AI tool to write the change, that's fine. Read and test it yourself first, and be ready to explain it.

The `issues/` folder is the maintainer's own tracker. Use GitHub issues instead of adding files there.

This project is maintained in spare time, so a reply may take a while. A polite nudge on the issue or pull request is welcome.

## License

By contributing, you agree that your contribution is available under the MIT license in [LICENSE](LICENSE), and you confirm that you have the right to submit it.
