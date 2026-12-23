#!/bin/bash
# DoppelDock smoke tests.
#
#   tests/smoke.sh [/path/to/Electron-based.app]
#
# Static checks always run. With an Electron app, it also builds, changes,
# rebuilds and removes profiles in a temporary folder (nothing is launched).
# Removed test apps and data go to your Trash.
#
# CI passes Electron's own sample app (npm package "electron", re-signed ad hoc).

set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DD="$ROOT/doppeldock"
# Interpreter for running the script under test. Default: macOS's /bin/bash 3.2.
# Coverage runs set TEST_BASH to a newer bash so kcov can trace it.
RUN="${TEST_BASH:-/bin/bash}"
SRC="${1:-}"
PB=/usr/libexec/PlistBuddy
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

pass=0
fail=0
ok() {
  pass=$((pass + 1))
  printf '  ok    %s\n' "$1"
}
bad() {
  fail=$((fail + 1))
  printf '  FAIL  %s\n' "$1"
}
check() { # description, command...
  local d="$1"
  shift
  if "$@" >/dev/null 2>&1; then ok "$d"; else bad "$d"; fi
}
refuses() { # description, command... (must exit non-zero)
  local d="$1"
  shift
  if "$@" >/dev/null 2>&1; then bad "$d (was accepted)"; else ok "$d"; fi
}
plist() { $PB -c "Print :$2" "$1/Contents/Info.plist" 2>/dev/null; }
has_runtime() { [[ "$(codesign -dv "$1" 2>&1)" == *runtime* ]]; }
equals() { # description, actual, expected
  if [[ "$2" == "$3" ]]; then ok "$1"; else bad "$1 (got '$2', expected '$3')"; fi
}
fails_with() { # description, expected error text, command... (must fail with that text)
  local d="$1" msg="$2" out
  shift 2
  if out="$("$@" 2>&1)"; then
    bad "$d (was accepted)"
  elif [[ "$out" == *"$msg"* ]]; then
    ok "$d"
  else
    bad "$d (said: ${out##*$'\n'})"
  fi
}
# The menu and listings look in DOPPELDOCK_APPS_DIR (the test folder) too.
menu_run() { printf '%b' "$1" | DOPPELDOCK_APPS_DIR="${APPS:-}" "$RUN" "$DD" >/dev/null 2>&1; }
in_list() { [[ "$(DOPPELDOCK_APPS_DIR="$APPS" "$RUN" "$DD" list)" == *"$1"* ]]; }
in_profiles() { [[ "$(DOPPELDOCK_APPS_DIR="$APPS" "$RUN" "$DD" profiles)" == *"$1"* ]]; }
copy_cancelled() { printf 'n\n' | "$RUN" "$DD" new --app "$SRC" --name "Ci five" --mode copy --install-dir "$APPS"; }

echo "Static checks"
check "syntax under macOS's /bin/bash" /bin/bash -n "$DD"
if command -v shellcheck >/dev/null; then
  check "shellcheck (warnings and errors)" shellcheck -s bash -S warning "$DD" "$0"
else
  echo "  skip  shellcheck (not installed)"
fi
# Same shfmt as CI (shfmt-py 4.2.0); other versions may format slightly differently.
if [[ "$(shfmt --version 2>/dev/null)" == "v3.14.1" ]]; then
  check "shfmt (code style)" shfmt -d "$DD" "$0" "$ROOT/tests/coverage.sh" "$ROOT/tools/make-dmg.sh"
else
  echo "  skip  shfmt (needs v3.14.1, as in CI: uvx --from shfmt-py==4.2.0 shfmt)"
fi
check "help" "$RUN" "$DD" help
check "list" "$RUN" "$DD" list
check "menu opens, lists and quits" menu_run '2\nq\n'
refuses "refuses an unknown command" "$RUN" "$DD" frobnicate
refuses "refuses new without an app" "$RUN" "$DD" new --name x
refuses "refuses an option without a value" "$RUN" "$DD" new --app
refuses "refuses rebuild of a non-DoppelDock app" "$RUN" "$DD" rebuild /System/Applications/Calculator.app
equals "version string" "$("$RUN" "$DD" --version)" "DoppelDock $(sed -n 's/^VERSION="\(.*\)"$/\1/p' "$DD")"

# Every embedded JavaScript block must compile.
n=0
awk -v dir="$WORK" '
  /<<.JS.( |$)/ { inside = 1; n++; file = dir "/block" n ".js"; next }
  inside && /^JS$/ { inside = 0; close(file); next }
  inside { print > file }
' "$DD"
for f in "$WORK"/block*.js; do
  n=$((n + 1))
  check "JavaScript block $(basename "$f" .js) compiles" osacompile -l JavaScript -o "$WORK/$(basename "$f" .js).scpt" "$f"
done
((n >= 5)) && ok "found $n JavaScript blocks" || bad "expected at least 5 JavaScript blocks, found $n"

# The Mac app's own JavaScript, run with tests/gui_checks.js (nothing is shown or launched).
gui="$(grep -l 'function insertApp(' "$WORK"/block*.js | head -n 1)"
if [[ -f "$gui" ]]; then
  cat "$gui" "$ROOT/tests/gui_checks.js" >"$WORK/gui_checks.js"
  # Results go to stdout; system log noise on stderr is ignored unless osascript fails.
  if osascript -l JavaScript "$WORK/gui_checks.js" >"$WORK/gui_checks.out" 2>"$WORK/gui_checks.err"; then
    g=0
    while IFS= read -r line; do
      case "$line" in
        ok\ *) ok "${line#ok }" ;;
        FAIL\ *) bad "${line#FAIL }" ;;
        *) continue ;;
      esac
      g=$((g + 1))
    done <"$WORK/gui_checks.out"
    ((g == 11)) || bad "Mac app checks: expected 11 results, got $g"
  else
    bad "Mac app checks did not run: $(tail -n 1 "$WORK/gui_checks.err")"
  fi
else
  bad "Mac app code not found for its checks"
fi

# The website's structured data and llms.txt, run with tests/site_checks.js.
if osascript -l JavaScript "$ROOT/tests/site_checks.js" "$ROOT" >"$WORK/site_checks.out" 2>"$WORK/site_checks.err"; then
  s=0
  while IFS= read -r line; do
    case "$line" in
      ok\ *) ok "${line#ok }" ;;
      FAIL\ *) bad "${line#FAIL }" ;;
      *) continue ;;
    esac
    s=$((s + 1))
  done <"$WORK/site_checks.out"
  ((s == 5)) || bad "website checks: expected 5 results, got $s"
else
  bad "website checks did not run: $(tail -n 1 "$WORK/site_checks.err")"
fi

# ChatGPT keeps part of its data in CODEX_HOME. A stand-in app with its framework
# name is enough here; HOME points to the test folder, so ~/.codex-* stays there.
echo
echo "ChatGPT profile tests (stand-in app)"
GH="$WORK/gpt-home"
GA="$WORK/gpt-apps"
G="$GA/ChatGPT.app"
mkdir -p "$GH" "$G/Contents/MacOS" "$G/Contents/Resources"
cp /usr/bin/true "$G/Contents/MacOS/ChatGPT"
mkdir -p "$G/Contents/Frameworks/Codex Framework.framework/Versions/A/Resources"
cp /usr/bin/true "$G/Contents/Frameworks/Codex Framework.framework/Versions/A/Codex Framework"
ln -s A "$G/Contents/Frameworks/Codex Framework.framework/Versions/Current"
ln -s "Versions/Current/Codex Framework" "$G/Contents/Frameworks/Codex Framework.framework/Codex Framework"
ln -s Versions/Current/Resources "$G/Contents/Frameworks/Codex Framework.framework/Resources"
FP="$G/Contents/Frameworks/Codex Framework.framework/Versions/A/Resources/Info.plist"
$PB -c "Add :CFBundleIdentifier string com.openai.codex.framework" -c "Add :CFBundleExecutable string Codex Framework" \
  -c "Add :CFBundlePackageType string FMWK" "$FP" >/dev/null
$PB -c "Add :CFBundleIdentifier string com.openai.codex" -c "Add :CFBundleExecutable string ChatGPT" \
  -c "Add :CFBundlePackageType string APPL" -c "Add :CFBundleShortVersionString string 1.0" -c "Add :CFBundleVersion string 1" \
  -c "Add :NSDockTilePlugIn string x.docktileplugin" "$G/Contents/Info.plist" >/dev/null
codesign --force -s - "$G/Contents/Frameworks/Codex Framework.framework" 2>/dev/null
codesign --force -s - "$G" 2>/dev/null
gpt() { HOME="$GH" DOPPELDOCK_APPS_DIR="$GA" "$RUN" "$DD" "$@"; }
gpt_listed() { [[ "$(gpt sources)" == *"$G"* ]]; }
check "ChatGPT is offered as an app" gpt_listed
check "new ChatGPT profile (copy)" gpt new --app "$G" --name Two --mode copy --yes
C="$GA/ChatGPT Two.app"
W="$C/Contents/MacOS/doppeldock-launch"
CH="$(plist "$C" DoppelDockCodexHome)"
check "ChatGPT copy signature is valid" codesign --verify --deep --strict "$C"
check "ChatGPT copy has its own, marked CODEX_HOME" grep -q "local.doppeldock" "$CH/.doppeldock-profile"
check "CODEX_HOME is directly in the home folder" test "$(dirname "$CH")" = "$GH"
check "ChatGPT copy sets CODEX_HOME" grep -q 'export CODEX_HOME="$CODEX_DIR"' "$W"
check "ChatGPT copy does not update itself" grep -q 'CODEX_SPARKLE_ENABLED=false' "$W"
check "ChatGPT copy keeps DoppelDock's icon" sh -c "! $PB -c 'Print :NSDockTilePlugIn' '$C/Contents/Info.plist'"
check "change ChatGPT copy to launcher" gpt change "$C" --mode launcher
check "ChatGPT launcher passes CODEX_HOME" grep -q -- '--env "CODEX_HOME=$CODEX_DIR"' "$W"
equals "CODEX_HOME kept on change" "$(plist "$C" DoppelDockCodexHome)" "$CH"
check "remove ChatGPT profile, keep data" gpt remove "$C"
check "CODEX_HOME kept" test -d "$CH"
echo other >"$CH/.doppeldock-profile"
refuses "refuses someone else's CODEX_HOME" gpt new --app "$G" --name Two --yes
printf 'local.doppeldock.com.openai.codex.two\n' >"$CH/.doppeldock-profile"
check "new ChatGPT profile on kept data" gpt new --app "$G" --name Two --yes
check "remove ChatGPT profile and data" gpt remove "$C" --delete-data
check "CODEX_HOME moved to the Trash" test ! -e "$CH"

if [[ -z "$SRC" ]]; then
  echo
  echo "No Electron app given; skipping the profile tests."
else
  echo
  echo "Profile tests with $(basename "$SRC")"
  APPS="$WORK/apps"
  mkdir -p "$APPS"
  name="$(basename "$SRC" .app)"

  # launcher mode
  check "new (launcher)" "$RUN" "$DD" new --app "$SRC" --name "Ci one" --install-dir "$APPS" --data-dir "$WORK/data-one" --yes
  A="$APPS/$name Ci one.app"
  check "launcher app exists" test -x "$A/Contents/MacOS/doppeldock-launch"
  check "launcher signature is valid" codesign --verify --deep --strict "$A"
  check "launcher has a drawn icon" test -s "$A/Contents/Resources/doppeldock.icns"
  equals "launcher mode recorded" "$(plist "$A" DoppelDockMode)" launcher
  check "data folder marked" grep -q "local.doppeldock" "$WORK/data-one/.doppeldock-profile"
  check "launcher opens the original app" grep -q -- '--args --user-data-dir' "$A/Contents/MacOS/doppeldock-launch"

  # copy mode, with style and appearance
  check "new (copy, badge only, dark)" "$RUN" "$DD" new --app "$SRC" --name "Ci two" --mode copy --style badge \
    --appearance dark --color purple --install-dir "$APPS" --data-dir "$WORK/data-two" --yes
  B="$APPS/$name Ci two.app"
  exe="$(plist "$B" DoppelDockSourceExec)"
  check "copy signature is valid" codesign --verify --deep --strict "$B"
  check "copy keeps the hardened runtime" has_runtime "$B/Contents/MacOS/$exe"
  check "copy can load the maker's frameworks" sh -c "codesign -d --entitlements - --xml '$B/Contents/MacOS/$exe' 2>/dev/null | grep -q disable-library-validation"
  check "copy has no keychain access groups" sh -c "! codesign -d --entitlements - --xml '$B/Contents/MacOS/$exe' 2>/dev/null | grep -q keychain-access-groups"
  check "copy hands links to the original" sh -c "! $PB -c 'Print :CFBundleURLTypes' '$B/Contents/Info.plist'"
  equals "copy style recorded" "$(plist "$B" DoppelDockStyle)" badge
  check "copy starts in dark mode" grep -q '^EXTRA_ARG=--force-dark-mode$' "$B/Contents/MacOS/doppeldock-launch"

  # change and rebuild keep the profile
  check "change copy to launcher, light" "$RUN" "$DD" change "$B" --mode launcher --appearance light
  equals "changed mode" "$(plist "$B" DoppelDockMode)" launcher
  equals "changed appearance" "$(plist "$B" DoppelDockAppearance)" light
  equals "style kept on change" "$(plist "$B" DoppelDockStyle)" badge
  equals "data folder kept on change" "$(plist "$B" DoppelDockDataDir)" "$WORK/data-two"
  check "rebuild" "$RUN" "$DD" rebuild "$B"
  equals "appearance kept on rebuild" "$(plist "$B" DoppelDockAppearance)" light

  # things it must refuse
  refuses "refuses an existing profile name" "$RUN" "$DD" new --app "$SRC" --name "Ci one" --install-dir "$APPS" --data-dir "$WORK/data-x" --yes
  refuses "refuses a name with ../" "$RUN" "$DD" new --app "$SRC" --name "x/../../y" --install-dir "$APPS" --yes
  refuses "refuses an unknown appearance" "$RUN" "$DD" new --app "$SRC" --name "Ci three" --appearance blue --install-dir "$APPS" --yes
  mkdir -p "$WORK/foreign" && echo keep >"$WORK/foreign/file"
  refuses "refuses someone else's data folder" "$RUN" "$DD" new --app "$SRC" --name "Ci four" --install-dir "$APPS" --data-dir "$WORK/foreign" --yes
  check "foreign data untouched" grep -q keep "$WORK/foreign/file"
  refuses "refuses to remove an app it did not make" "$RUN" "$DD" remove "$SRC"
  check "source app untouched" codesign --verify --deep --strict "$SRC"

  # option parsing and colours: each run stops at the bad mode, after the options are checked
  for c in green blue purple pink orange teal red gray grey '#12AB9f'; do
    fails_with "colour $c is accepted" "mode must be" "$RUN" "$DD" new --app "$SRC" --name "Ci c" --color "$c" --mode bogus --install-dir "$APPS" --yes
  done
  fails_with "all new options are parsed" "mode must be" "$RUN" "$DD" new --app "$SRC" --name "Ci o" --badge AB --style tint \
    --appearance light --data-dir "$WORK/data-o" --adopt-data-dir --install-dir "$APPS" --mode bogus --yes
  fails_with "refuses an unknown colour" "unknown colour" "$RUN" "$DD" new --app "$SRC" --name "Ci c" --color mauve --install-dir "$APPS" --yes
  fails_with "refuses a short colour code" "unknown colour" "$RUN" "$DD" new --app "$SRC" --name "Ci c" --color '#12' --install-dir "$APPS" --yes
  fails_with "refuses an unknown option" "unknown option" "$RUN" "$DD" new --bogus
  fails_with "own icon asks before copying" "cancelled" copy_cancelled

  # an updater (Squirrel's ShipIt) waits beside the running app and swaps it only after it quits
  (exec -a "ShipIt $(plist "$SRC" CFBundleIdentifier).ShipIt" sleep 60) &
  updater=$!
  fails_with "copy waits while an update is being installed" "installing an update" "$RUN" "$DD" new --app "$SRC" \
    --name "Ci upd" --mode copy --install-dir "$APPS" --data-dir "$WORK/data-upd" --yes
  (exec -a "$SRC/Contents/MacOS/$exe" sleep 60) &
  running=$!
  check "copy goes ahead while an update waits for the app to quit" "$RUN" "$DD" new --app "$SRC" \
    --name "Ci upd" --mode copy --install-dir "$APPS" --data-dir "$WORK/data-upd" --yes
  kill "$updater" "$running" 2>/dev/null
  wait "$updater" "$running" 2>/dev/null
  check "remove the update test profile" "$RUN" "$DD" remove "$APPS/$name Ci upd.app" --delete-data

  # signing with an Apple team (docs/design-stable-signing.md); CI has no Apple certificate
  check "teams runs" "$RUN" "$DD" teams
  fails_with "refuses a malformed team" "team ID is 10" "$RUN" "$DD" new --app "$SRC" --name "Ci t" --mode copy \
    --sign-team abc --install-dir "$APPS" --yes
  fails_with "a team needs an own icon copy" "only applies" "$RUN" "$DD" new --app "$SRC" --name "Ci t" \
    --sign-team ABCDE12345 --install-dir "$APPS" --yes
  fails_with "change refuses a team for the same icon" "only applies" "$RUN" "$DD" change "$B" --sign-team ABCDE12345
  fails_with "a missing certificate stops before building" "no valid Apple signing certificate" "$RUN" "$DD" change "$B" \
    --mode copy --sign-team ZZZZZZZZZ9
  equals "a failed signing leaves the profile as it was" "$(plist "$B" DoppelDockMode)" launcher
  fails_with "a team is compared in capitals" "certificate for team ZZZZZZZZZ9" "$RUN" "$DD" new --app "$SRC" --name "Ci t" \
    --mode copy --sign-team zzzzzzzzz9 --install-dir "$APPS" --yes
  # a copy whose team's certificate is gone: rebuild stops and keeps the copy (the launcher then opens it)
  check "new (copy) for the missing-certificate test" "$RUN" "$DD" new --app "$SRC" --name "Ci gone" --mode copy \
    --install-dir "$APPS" --data-dir "$WORK/data-gone" --yes
  G="$APPS/$name Ci gone.app"
  $PB -c "Add :DoppelDockSignTeam string ZZZZZZZZZ9" "$G/Contents/Info.plist"
  before="$(codesign -dvvv "$G/Contents/MacOS/$exe" 2>&1 | grep -m1 '^CDHash=')"
  fails_with "rebuild stops when the team's certificate is gone" "no valid Apple signing certificate" "$RUN" "$DD" rebuild "$G"
  equals "the copy is left as it was" "$(codesign -dvvv "$G/Contents/MacOS/$exe" 2>&1 | grep -m1 '^CDHash=')" "$before"
  check "change --sign-team none brings it back to ad hoc" "$RUN" "$DD" change "$G" --sign-team none
  equals "no team after going back to ad hoc" "$(plist "$G" DoppelDockSignTeam)" ""
  check "remove the missing-certificate test profile" "$RUN" "$DD" remove "$G" --delete-data
  if [[ -n "${DOPPELDOCK_TEST_TEAM:-}" ]]; then # an Apple signing team on this Mac (doppeldock teams)
    check "new (copy, signed by a team)" "$RUN" "$DD" new --app "$SRC" --name "Ci team" --mode copy \
      --sign-team "$DOPPELDOCK_TEST_TEAM" --install-dir "$APPS" --data-dir "$WORK/data-team" --yes
    T="$APPS/$name Ci team.app"
    equals "team recorded" "$(plist "$T" DoppelDockSignTeam)" "$DOPPELDOCK_TEST_TEAM"
    equals "copy signed by the team" "$(codesign -dv "$T/Contents/MacOS/$exe" 2>&1 | sed -n 's/^TeamIdentifier=//p')" "$DOPPELDOCK_TEST_TEAM"
    check "requirement names the team, not the certificate" sh -c "codesign -d -r- '$T/Contents/MacOS/$exe' 2>&1 | grep -Eq 'leaf\[subject.OU\] = \"?$DOPPELDOCK_TEST_TEAM\"?'"
    check "team-signed copy passes its signature check" codesign --verify --deep --strict "$T"
    check "change back to ad hoc" "$RUN" "$DD" change "$T" --sign-team none
    equals "ad hoc again" "$(plist "$T" DoppelDockSignTeam)" ""
    check "remove the team test profile" "$RUN" "$DD" remove "$T" --delete-data
  else
    echo "  skip  signing by a team (set DOPPELDOCK_TEST_TEAM to one from 'doppeldock teams')"
  fi
  fails_with "change needs an app" "usage" "$RUN" "$DD" change
  fails_with "change refuses an unknown option" "unknown option" "$RUN" "$DD" change "$B" --bogus
  fails_with "change refuses an unknown colour" "unknown colour" "$RUN" "$DD" change "$B" --color mauve
  fails_with "change refuses a non-DoppelDock app" "not made by DoppelDock" "$RUN" "$DD" change "$SRC"
  fails_with "rebuild refuses an unknown option" "unknown option" "$RUN" "$DD" rebuild --bogus
  fails_with "rebuild takes one app" "one app path" "$RUN" "$DD" rebuild "$B" "$B"
  fails_with "remove refuses an unknown option" "unknown option" "$RUN" "$DD" remove --bogus
  fails_with "remove takes one app" "one app path" "$RUN" "$DD" remove "$B" "$B"
  fails_with "install refuses an unknown option" "unknown option" "$RUN" "$DD" install --bogus

  # change colour, badge and style
  check "change colour, badge and style" "$RUN" "$DD" change "$B" --color red --badge Q --style tint
  equals "colour changed" "$(plist "$B" DoppelDockColor)" "#E03131"
  equals "badge changed" "$(plist "$B" DoppelDockBadge)" Q
  equals "style changed" "$(plist "$B" DoppelDockStyle)" tint

  # listing (DOPPELDOCK_APPS_DIR adds the test folder to where DoppelDock looks)
  check "list shows the profiles" in_list "Ci one"
  check "profiles lists the test profiles" in_profiles "$name Ci two.app"

  # installed with Homebrew: copies must call the stable "opt" path, not the versioned Cellar one
  BREW="$WORK/brew"
  mkdir -p "$BREW/Cellar/doppeldock/9.9.9/bin" "$BREW/opt/doppeldock/bin"
  cp "$DD" "$BREW/Cellar/doppeldock/9.9.9/bin/doppeldock"
  ln -s "../../../Cellar/doppeldock/9.9.9/bin/doppeldock" "$BREW/opt/doppeldock/bin/doppeldock"
  check "new (copy) from a Homebrew install" "$RUN" "$BREW/opt/doppeldock/bin/doppeldock" new --app "$SRC" --name "Ci brew" \
    --mode copy --install-dir "$APPS" --data-dir "$WORK/data-brew" --yes
  check "copy from Homebrew calls the opt path" grep -q "^DOPPELDOCK=$(cd "$BREW" && pwd -P)/opt/doppeldock/bin/doppeldock\$" "$APPS/$name Ci brew.app/Contents/MacOS/doppeldock-launch"
  check "remove the Homebrew test profile" "$RUN" "$DD" remove "$APPS/$name Ci brew.app" --delete-data

  # install the DoppelDock app
  check "install the DoppelDock app" "$RUN" "$DD" install --dir "$APPS"
  check "DoppelDock app signature is valid" codesign --verify --deep --strict "$APPS/DoppelDock.app"
  check "DoppelDock app bundles this script" cmp -s "$DD" "$APPS/DoppelDock.app/Contents/Resources/doppeldock"

  # a copy made from a temporary download calls the installed DoppelDock app to rebuild
  TMPS="$(mktemp -d)"
  cp "$DD" "$TMPS/doppeldock"
  check "new (copy) from a temporary download" env DOPPELDOCK_APPS_DIR="$APPS" "$RUN" "$TMPS/doppeldock" new --app "$SRC" \
    --name "Ci temp" --mode copy --install-dir "$APPS" --data-dir "$WORK/data-temp" --yes
  check "copy from a download calls the installed app" grep -qF "DOPPELDOCK=$APPS/DoppelDock.app/Contents/Resources/doppeldock" \
    "$APPS/$name Ci temp.app/Contents/MacOS/doppeldock-launch"
  check "remove the download test profile" "$RUN" "$DD" remove "$APPS/$name Ci temp.app" --delete-data
  rm -rf "$TMPS"

  # the Terminal menu: new, update and remove a profile
  check "menu: new profile" menu_run "1\n$SRC\nMenu one\n2\nn\nq\n"
  check "menu: profile made" test -d "$APPS/$name Menu one.app"
  check "menu: update a profile" menu_run "3\n$APPS/$name Menu one.app\nq\n"
  check "menu: remove a profile and its data" menu_run "4\n$APPS/$name Menu one.app\ny\ny\nq\n"
  check "menu: profile removed" test ! -e "$APPS/$name Menu one.app"
  check "menu: back out of new profile" menu_run "1\nq\nq\n"
  check "menu: unknown choice" menu_run "9\nq\n"

  # remove (to the Trash)
  check "remove launcher with its data" "$RUN" "$DD" remove "$A" --delete-data
  check "launcher app gone" test ! -e "$A"
  check "launcher data gone" test ! -e "$WORK/data-one"
  check "remove second profile, keep data" "$RUN" "$DD" remove "$B"
  check "kept data still there" test -f "$WORK/data-two/.doppeldock-profile"
fi

echo
echo "$pass passed, $fail failed"
((fail == 0))
