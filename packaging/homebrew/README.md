# Homebrew cask

Maintainer notes. The cask is **not published yet**, so `brew install --cask dshbar` does not work. It waits for signed and notarized releases.

## How it is published

The release workflow renders [`dshbar.rb.template`](dshbar.rb.template) with [`update-homebrew-cask.sh`](../../scripts/update-homebrew-cask.sh), using the version and checksum of the archive it just built. It then pushes `Casks/dshbar.rb` to the tap. Without a `HOMEBREW_TAP_TOKEN` secret, it only validates the cask and skips the push.

One-time setup:

1. Create a public `riesbri/homebrew-tap` repository with a `Casks/` folder.
2. Add a `HOMEBREW_TAP_TOKEN` Actions secret with contents write access to it. Set the `HOMEBREW_TAP_REPO` variable to use another repository.
3. Run `brew audit --cask --online` and `brew style` on the first cask, and test install, upgrade and zap on a clean Mac.

To check the cask locally:

```sh
sh scripts/test-homebrew-cask.sh
```

## What it removes

`brew uninstall --cask --zap dshbar` deletes `~/Library/Application Support/DshBar`, the status caches, the widget data and the preferences. It cannot remove hooks from Claude Code or Codex, or the plugin from a Harness profile. The cask's caveats tell users to run the bundled installers with `--uninstall` first.

## In the app

DshBar detects a cask install from the Caskroom folder, without running `brew`. It then turns off its own update check and offers **Upgrade with Homebrew**, which runs `brew upgrade --cask dshbar` and relaunches the app.

For tests, `DSHBAR_CASKROOM_DIR` and `DSHBAR_BREW` override the Caskroom folders and the `brew` executable.
