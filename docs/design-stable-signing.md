# Design: keep an own icon copy's keychain access across updates

Status: implemented and verified, 2026-12-11 (revised after two independent
reviews)

## Problem

An own icon copy (copy mode) shares the original app's keychain item, for
example "Claude Safe Storage", which holds the key that encrypts the app's
sign-in. Every time the original app updates, the copy rebuilds itself and is
re-signed ad hoc. macOS then treats it as a new app:

1. It asks whether the copy may use "*App* Safe Storage".
2. The app has usually already asked and been refused, so it runs without its
   encryption key: it can't read the saved sign-in ("cannot decrypt tokens")
   and can't save a new one ("tokens will not persist"). Why the app is
   refused instead of waiting for the answer is inside the app, not DoppelDock.
3. The user has to choose **Always Allow**, quit, reopen and sign in again,
   after every update of the original app.

Evidence on a Mac with a Claude copy (macOS 27.2): the item's access list has
one `cdhash H"…"` entry per rebuild, and its partition list has one `cdhash:…`
entry per rebuild, next to the maker's `teamid:…`.

## How macOS decides (measured, not assumed)

A login-keychain item has two gates; both must pass without a prompt:

| Gate | Stores | Ad hoc copy | Self-signed certificate | Apple-issued certificate (team ID) |
|---|---|---|---|---|
| Access list (trusted apps) | the app's designated requirement | `cdhash H"…"`: changes every rebuild | `identifier "…" and certificate leaf = H"…"`: stable | default pins the certificate (Apple Development: its common name); with the explicit requirement below: identifier + team, stable |
| Partition list | the app's partition ID | `cdhash:…`: changes every rebuild | `cdhash:…`: **changes every rebuild** | `teamid:TEAM`: stable |

Measured with a small test program signed with a self-signed code-signing
certificate (`codesign` sets no team ID, even when the certificate has an OU):

- In a keychain made with `security create-keychain` (it records no partition
  list), a rebuild signed with the same certificate and identifier read the
  item with no prompt; an ad hoc rebuild was refused.
- In the login keychain, the item got partition `cdhash:<hash>`. A rebuild
  signed with the same certificate was refused (`errSecAuthFailed`, with
  interaction off): **a self-signed certificate does not fix this.**

A stable partition ID needs a team ID, and only an Apple-issued certificate
gives one. Measured with a free Apple ID's personal-team "Apple Development"
certificate and the explicit requirement below: the item got partition
`teamid:<TEAM>` and an access-list entry with that requirement, and a second
build with a different code hash read it with no prompt (interaction off),
while an ad hoc build was still refused.

The certificate is only listed as valid once Apple's "Worldwide Developer
Relations – G3" intermediate is in the keychain. Xcode usually installs it; on
a Mac that only has the old, expired WWDR intermediate, install
`https://www.apple.com/certificateauthority/AppleWWDRCAG3.cer`.

## Options

### A. Sign copies with an Apple-issued certificate the user has (recommended, opt-in)

If the Mac has a code-signing identity issued by Apple, DoppelDock can sign
copies with it instead of ad hoc. The copy gets partition `teamid:TEAM` and a
designated requirement that stays the same across rebuilds, so **Always Allow**
on "*App* Safe Storage" is needed once per profile.

Where the identity comes from:

- a **free Apple ID** added to Xcode (Settings › Accounts › Manage Certificates
  › + › Apple Development), which makes a personal team; no paid membership;
- or a paid Apple Developer Program membership.

Behaviour:

- New option `--sign-team <TEAM>` on `new` and `change` (`none` goes back to ad
  hoc), and `doppeldock teams` to list usable teams; `rebuild` reuses the stored
  team. The Mac app shows a **Sign with** menu when a usable identity exists.
  Default stays ad hoc.
- DoppelDock stores the **team ID** (`DoppelDockSignTeam`), not a certificate
  hash, and at each rebuild picks a currently valid identity of that team, so a
  renewed certificate is used automatically.
- Which identities are usable: `security find-identity -v -p codesigning` lists
  the valid ones (trusted chain, not expired). DoppelDock keeps those named
  "Apple Development", "Developer ID Application" or "Mac Developer" whose
  certificate is issued by Apple Inc. and has a team ID as its organisational
  unit, which is what `codesign` records as the TeamIdentifier. It does not
  sign a test file to find out, because every signature would ask for the
  login password. After signing the copy it checks that `codesign -dv` shows
  the expected TeamIdentifier. Self-signed identities never qualify (see above).
- Only the copy's own app process (the maker's main binary in
  `Contents/MacOS`) is signed with the team: that is the process the keychain
  checks. The bundle and its wrapper script stay ad hoc, so each rebuild uses
  the certificate once (one password prompt with **Allow**).
- Signing: the same two `codesign` calls as today, with `-s <identity>` instead
  of `-s -`, `--timestamp=none` (no network) and an explicit designated
  requirement, from the first team-signed build on (the access list records the
  requirement when the user chooses Always Allow):

  ```
  designated => identifier "<bundle id>" and anchor apple generic
    and certificate leaf[subject.OU] = "<TEAM>"
    and certificate 1[field.1.2.840.113635.100.6.2.1] exists
  ```

  It is no wider than the `teamid:` partition gate, survives certificate
  renewal, and the last clause limits it to Apple's developer certificates.
- Hardened runtime and `disable-library-validation` stay (the maker's frameworks
  are still signed by the maker's team). Entitlements are adapted as today: the
  ones that need a provisioning profile are removed.
- **If signing fails at rebuild** (identity missing or expired, keychain locked,
  key prompt denied), DoppelDock does not fall back to ad hoc, which would bring
  the lost sign-in back. It keeps the previous copy, opens it (the existing
  "Update failed; opening the previous version" path), and says why.
- When the chosen certificate expires within 30 days, the build output (and so
  the profile's log) warns (personal-team certificates last a year). Renewing in
  Xcode is enough; the next rebuild picks up the new certificate. A launcher
  notification for this is left for later.
- The setting is read from the copy's Info.plist, which the user can write. It
  must look like a team ID (10 letters or digits) and only chooses among the
  user's own valid Apple identities, so a changed value can't widen anything.

Security costs, to state plainly in `docs/security.md`:

- **Signing key access.** `codesign` needs the identity's private key; macOS
  asks for the login password the first time. If the user chooses Always Allow
  there, any program running as the user can call `codesign` silently, sign its
  own code with the copy's identifier and team, and read "*App* Safe Storage"
  without a prompt. Today that takes a visible prompt. Choosing **Allow** keeps
  the prompt, once per rebuild (that is, after each update of the original
  app). DoppelDock recommends Allow; the README says what Always Allow means.
- **Team access to the maker's item.** After Always Allow, the item lists
  `teamid:<your team>`: any app signed by that team on this Mac passes the
  partition gate for it. `remove` cannot undo this (it needs the login
  password); the doc says how to remove it in Keychain Access.
- **Name in the signature.** A personal-team certificate's name contains the
  Apple ID e-mail address, and the access list then shows it. The copy never
  leaves the Mac, but the user should know.
- The copy is still not signed by the app's maker; everything in "What it does
  not promise" stays true. DoppelDock never reads, exports or creates private
  keys.

Other costs: Xcode (or a developer account) once; switching an existing copy
from ad hoc to team-signed costs one more prompt and one more sign-in.

Likely bonus, to verify: privacy permissions (camera, microphone, screen
recording) are also keyed to the designated requirement and should survive
rebuilds too.

### B. Use launcher mode (works today, no account)

Turning off "Show its own icon in the Dock" runs the original, maker-signed app
with the profile's data folder. The keychain sees the original app, so there is
no prompt and no lost sign-in; the open window shows the original icon. The
README points to this for anyone who can't or won't use option A.

### C. Rejected

- **Self-made certificate.** Measured above: the partition list pins the exact
  build.
- **A dedicated keychain without partition lists.** The measurement suggests a
  self-signed copy would keep access there, but the app only uses its default
  keychain search list, so DoppelDock would have to change the user's search
  list and store that keychain's unlock password.
- **The copy's own keychain item.** Electron names it from the app name inside
  `app.asar`, not from the bundle, so this needs patching the app; and an ad hoc
  creator still gets a `cdhash:` partition.
- **A stable launcher binary as the keychain client.** The keychain checks the
  process that calls it, which is the app's own main process.
- **Adding each rebuild to the item's partition list.** Needs the user's login
  password; a tool must never ask for or hold it.
- **`--use-mock-keychain`.** The app would encrypt its sign-in with a publicly
  known key: as good as plain text.
- **Keeping the copy's code hash stable.** The bundle signature covers
  Info.plist and all resources (`app.asar`), which change with every update.

### Mitigation for ad hoc copies (today, and for users without option A)

After a rebuild, the first start is refused. The "Updating to version …"
notification adds: "macOS will ask about *App* Safe Storage: choose Always
Allow, then quit and reopen *Profile*." The README's "Good to know" says the
same and that it repeats after each update unless the copy is team-signed or
launcher mode is used.

## Verification (before release)

1. Done (see above): free Apple ID personal team, explicit requirement,
   partition `teamid:TEAM`, a rebuild reads the item without a prompt.
2. A Claude copy signed that way: allow once, force a rebuild (change
   `DoppelDockSourceVersion`), reopen. Expect no prompt and still signed in.
3. On Apple silicon: the copy starts with hardened runtime and loads the
   maker's frameworks.
4. Certificate expiry: in a VM with the clock moved past `notAfter`, check
   whether a copy signed without a timestamp still passes the keychain gates;
   then that a rebuild with a renewed certificate does.
5. Signing failure (no identity, locked keychain, denied key prompt): the
   previous copy opens and the message says why.
6. `tests/smoke.sh`: option parsing, refusal of an identity without a team ID,
   the Info.plist key, the failure path. CI has no Apple identity, so the
   signing itself is tested locally only; CONTRIBUTING.md says so.

## Not in scope

- Removing the stale `cdhash` entries already on the item (needs the login
  password; harmless).
- Notarization or distribution of copies: they never leave the Mac.
