# AGENTS.md

Notes for coding agents working on Farside. The README explains the product; this file says how to build, test and release it, and what can go wrong.

## What it is

- **`iOS/`**: the iPhone and iPad app (SwiftUI, iOS 18). `API.swift` is the pinned HTTPS client; `Chats.swift` holds most screens.
- **`Mac/`**: the Mac helper, plain Node (`*.mjs`, no packages, no build step) plus small Swift programs (`Activation.swift` → `SidecarHost`, and others).
  - `bridge.mjs`: the HTTPS server, pairing and tokens. `devices.mjs`: the pairing store, where there is one.
  - `aside.mjs`: actions through the `aside` CLI. `catalog.mjs`: read-only reads of Aside's SQLite and files.
  - `setup.mjs`: what every `*.command` runs. `refresh.mjs`: auto-renew. `release.mjs`: Update on iPhone.
- **`Resign/`**: Rust, optional. Without Rust the app links `stub.c` and leaves three features out.
- **`Tests/`**: Node tests, shell tests, and `*Client.swift` programs that the Node tests compile together with real `iOS/` sources.
- The Mac side keeps the project's first name, Sidecar: `~/Library/Application Support/SidecarChat/`, login agents `local.sidecar.chat.*`.

## Never run these unless the owner asks

The owner's Mac usually has a **live helper with paired devices**. These act on it, on launchd, on the Keychain or on a phone, whatever folder or branch you are in:

- Any `Mac/*.command`. They are all symlinks to `Install.command`, which acts on its own file name. Keep them symlinks.
- `node Mac/setup.mjs <anything>` with your real home folder. `update` ends the running helper, `unpair` signs out every device without asking, `devices <id>` removes one without asking.
- `node Mac/refresh.mjs run|install|uninstall` (builds, signs and installs on the phone, then updates the helper).
- `node Mac/release.mjs` in any form. It publishes an update and updates the helper. `--setup` makes Keychain items.
- `launchctl` on `local.sidecar.chat.*`, `security` on Farside's items, `xcrun devicectl`, and `xcodebuild` with a real device as destination.
- Don't read or edit `~/Library/Application Support/SidecarChat/`. It holds the pairing, and the helper runs from the copies there, not from the repo.

**Committing can ship.** With auto-renew on, the Mac installs the last commit of the checkout it was set up from (not uncommitted edits) on the phone and the helper, at the next renewal or when the phone taps Update from Mac. Work in a separate git worktree and leave that checkout's branch alone.

## Build

Needs macOS on Apple silicon, Xcode 26 or newer with the iOS platform, Node 22.13 or newer (`node:sqlite`). XcodeGen only when the project changes. Rust is optional.

```sh
xcodebuild -project Farside.xcodeproj -scheme Farside -configuration Release \
  -destination 'generic/platform=iOS' -derivedDataPath /tmp/farside-dd \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" build
```

- If a `Farside Push` scheme exists, build it too with `-configuration Push`. The default scheme and `Release` must stay free of the push entitlement.
- "Rust isn't installed" is a warning, not a failure. The build then writes a stub under `Resign/target/` (ignored by git).
- `project.yml` is the source of `Farside.xcodeproj`, with `sources: [iOS]`. After you add, remove or rename a Swift file, or change `project.yml`, run `xcodegen generate` and commit the project. Check that the diff holds only your change; another XcodeGen version can also change `LastUpgradeCheck`.
- `project.pbxproj` is where branches conflict. Don't merge it by hand: take one side and run `xcodegen generate`.

## Test

Run from the repo root (tests use relative paths), one run at a time (one test binds port 47519):

```sh
node --test Tests/*.test.mjs
for t in Tests/*.test.sh; do sh "$t"; done
```

- About 20 seconds. Several tests compile Swift with `swiftc`, so they need Xcode and fail on Linux. The pairing lock is macOS-only too.
- `cargo test --release -- --ignored` in `Resign/Tunnel/` needs Rust and goes through public relays. Say so if you did not run it.
- The tests are safe next to a live helper: they use a temporary home folder, port 47519, a stand-in for Apple's push service, and fake launchd jobs. Keep it that way:
  - **launchd and the Keychain ignore `HOME`.** A fake home folder does not protect the real login agents. Where code that starts or stops a login agent takes a `jobs` argument, tests always pass a fake one. Never let a test reach the default.
  - Port 47518 belongs to the installed helper. The Swift test clients read `FARSIDE_TEST_PORT`.
  - To test code that calls `launchctl`, point `FARSIDE_LAUNCHCTL` at a script that records its arguments, where the code reads that variable. Never let a test call the real one.
- Each `*Client.swift` is compiled with a fixed list of `iOS/` files, written out in the `.test.mjs` that runs it. If one of those files starts to need another, add it to every list.
- Nothing tests the SwiftUI views. For a change in `iOS/Chats.swift` and other views, build, and say what you could not check.
- Auto-renew runs only `Tests/*.test.mjs` before it installs. A flaky test there blocks renewals, so no sleeps that decide a result.
- A few tests depend on timing and can fail while the Mac is busy with other builds. Run that file again by itself before you believe the failure. Don't stop processes you didn't start to quiet the Mac down.
- Write the test first and see it fail. A test that still passes with the fix taken out proves nothing; several such tests were found in review.

## Release, and how code reaches devices

- **Helper:** `Update.command` copies the files in `resources` (`Mac/setup.mjs`) into Application Support and ends the running helper. A new `Mac/*.mjs` file must be added to `resources` and to the copy lists in the tests, or the installed helper breaks. `SidecarPush` is copied only by `Notifications.command`.
- **App:** auto-renew (`Mac/refresh.mjs`) or Update from Mac: last commit → Node tests → Release build → install on one device → helper update.
- **Update on iPhone:** `node Mac/release.mjs <version> --notes "…"`. A version is published once. The public key in `iOS/AppUpdate.swift` is the owner's: leave it.
- **A version:** set `MARKETING_VERSION` in `project.yml`, run `xcodegen generate`, add the entry on top of `CHANGELOG.md`, commit as `Farside 1.7: what is new`. Only the owner decides to release.
- An older helper must keep working with a newer app, and the other way round: the two update at different times. Answer an unknown action with an error the app can show, and keep reading the older file shapes.

## Rules the code keeps

- The phone sends its token only inside a connection whose certificate matches the pin. Nothing is sent before that check.
- The helper accepts a fixed list of actions and checks every input. In `bridge.mjs`, an action that is not in the read-only list needs a nonce and then reaches the Aside dispatcher: a new internal action is callable by every paired device unless you stop it there.
- Reads may open only what the session list shows, plus `readableChild` and `readableArchived`. Private (incognito) sessions never leave the Mac. Read-only labels in the app are not the guard; `Mac/aside.mjs` is.
- Aside's databases are opened read-only. Farside only uses the `aside` CLI and never works around its sign-in.
- No secret in a log, an error text, an argument or an environment variable. Keys go through a pipe into the Keychain.
- Once `Mac/devices.mjs` exists, `pairing.json` changes only through its `update()` (a file lock across processes). Never call `update()` inside another `update()`.
- Where the app knows several Macs, everything kept for a Mac is filed under its certificate fingerprint and must be deleted with it, delivered notifications included. Never read "the current Mac" at the moment of sending.
- Every way a device loses its access (removed, replaced by pairing again, another Aside account) must also end its tunnel, its key files, its alerts and the kept copy of an older pairing file. A new way needs all of these.
- What goes to Apple for an alert is one of a few fixed sentences. No title, text, app name or session ID.

## Style

- Plain words and short sentences, in the README, comments, commit messages and texts the user sees. Say what happens for the user.
- Comments say why, not what. `ponytail:` marks a known shortcut and what would replace it.
- Dense code with long lines is the house style. Match the file you are in. No new dependencies.
- Commit subjects are a plain sentence without a prefix: "Say so when Aside isn't open on the Mac".
- Update the README where a sentence becomes false, and its file list under Develop when you add a file. It is the only documentation.
- A PR description says what was tested and what was not, and no more. "N tests pass" is checked by running them.

## This fork

- `origin` is the owner's fork; `upstream` is the original. `gh` picks the original by default for a fork: always pass `--repo` with the fork to `gh pr create`, `gh pr comment` and the rest. Nothing goes upstream unless the owner says so.
- Feature branches are stacked: each PR has the one below it as base, and a fix goes on the branch it belongs to. Then merge each branch into the one above, bottom to top, and run the tests at each step. Don't rebase or force-push shared branches.
- The repo is public. Keep addresses, device names and anything from the pairing files out of commits, PRs and comments.
- Open draft PRs, and don't merge them: the owner reads and merges.
