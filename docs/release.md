# Releases

Diffy requires macOS 26 and is ad-hoc signed — not Developer ID signed or notarized. Public updates ship through the Homebrew Cask tap.

## Before packaging

- `swift test` green, then `./script/build_and_run.sh` and the GUI checks for the release.
- Bump the version in **both** scripts: the default `VERSION` in `script/package_release.sh` and the version written by `script/build_and_run.sh` for dev builds.
- Check the last tag before picking a number — tags live only on the remote, so fetch first:

```bash
git fetch --tags
git tag --sort=-creatordate | head -3
```

## Package

```bash
./script/package_release.sh <version> <build>
```

Builds, ad-hoc signs, and creates `dist/release/Diffy-<version>.zip`, then verifies the app extracted from that archive and prints the zip's SHA256. The `diffy` CLI ships inside the bundle at `Contents/Helpers/diffy` (built as `diffy-cli`, signed before the bundle). Check it in the extracted app: `Contents/Helpers/diffy version` prints the release version and protocol.

## Publish the GitHub Release

```bash
gh release create v<version> \
  dist/release/Diffy-<version>.zip \
  --repo tiliakoos/diffy \
  --title "v<version> — <headline>" \
  --notes "<markdown release notes>"
```

`gh` creates the `v<version>` tag, uploads the zip, and publishes in one step. If the upload fails (an HTTP 408 happened on 0.15.0), `gh` cleans up the half-made release and tag; check with `gh release list` and run the same command again.

## Update the Cask

In the `tiliakoos/homebrew-diffy` tap repo (`Casks/diffy.rb`):

1. Bump `version` and `sha256` (the SHA256 printed by the packaging script). Keep `depends_on macos: ">= :tahoe"` and the `binary "#{appdir}/Diffy.app/Contents/Helpers/diffy"` stanza that links the CLI (0.15.0 and later), and the caveat telling users to quit and reopen Diffy after upgrading (a copy left running from before the upgrade doesn't answer the CLI).
2. Commit and push, then fast-forward Homebrew's own tap clone before auditing:

```bash
TAP="$(brew --repository)/Library/Taps/tiliakoos/homebrew-diffy"
git -C "$TAP" fetch <path-to-local-homebrew-diffy> main && git -C "$TAP" merge --ff-only FETCH_HEAD
brew audit --cask tiliakoos/diffy/diffy
brew fetch --cask tiliakoos/diffy/diffy --force
brew style tiliakoos/diffy
```

`brew audit` hard-fails when Xcode is older than the running macOS; until that is fixed, `brew fetch` (downloads and verifies the SHA) and `brew style` are the checks that run.

Users get the release via `brew upgrade --cask diffy`. Because the builds are ad-hoc signed, they must run `xattr -dr com.apple.quarantine /Applications/Diffy.app` after every install or upgrade, then reopen Diffy — Homebrew 5.x removed `--no-quarantine` and does not auto-remove the quarantine xattr for third-party tap casks.

## Sparkle

Sparkle is linked unconditionally, but update checks activate only when the app bundle contains both `SUFeedURL` and `SUPublicEDKey`. `package_release.sh` writes those keys only when both env vars are set — so debug/dev builds leave Check for Updates disabled rather than hitting a live feed:

```bash
export DIFFY_SPARKLE_FEED_URL="https://your-github-pages-site/appcast.xml"
export DIFFY_SPARKLE_PUBLIC_KEY="your-sparkle-eddsa-public-key"
./script/package_release.sh <version> <build>
```

After packaging, Sparkle's `generate_appcast` tool on `dist/release` produces the appcast to publish alongside the zip (for example via GitHub Pages and Releases). Until an appcast is deliberately published, updates are delivered through the Homebrew Cask tap only.
