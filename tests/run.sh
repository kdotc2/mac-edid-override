#!/bin/bash
# Runs all tests with simulated displays and a temporary home folder.
# Real displays, launchd and installed files are never touched.
set -e

REPO="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK:?}"' EXIT
FAILED=0

check() { # description, then a command that must succeed
    local description="$1"
    shift
    if "$@"; then
        echo "ok    $description"
    else
        echo "FAIL  $description"
        FAILED=1
    fi
}

echo "Compiling..."
FLAGS=(-fmodules -framework Foundation -framework CoreGraphics -framework IOKit -framework AppKit -include "$REPO/tests/fake_displays.h")
clang "${FLAGS[@]}" -o "$WORK/unit" "$REPO/tests/test_edid_override.m"
clang "${FLAGS[@]}" -o "$WORK/app" "$REPO/edid_override.m"

mkdir "$WORK/unit-files"
"$WORK/unit" "$WORK/unit-files" "$REPO/edids/dell-u4025qw.bin" >/dev/null 2>"$WORK/unit.log" && UNIT=0 || UNIT=1
grep '^FAIL' "$WORK/unit.log" || true
check "unit tests: retries, validation, adding modes" [ "$UNIT" = 0 ]

# Stand-ins for clang (installs the simulated app) and launchctl (does nothing)
mkdir "$WORK/bin"
cat > "$WORK/bin/clang" <<STUB
#!/bin/bash
while [ \$# -gt 0 ]; do [ "\$1" = -o ] && OUT="\$2"; shift; done
rm -f "\$OUT"
case "\$OUT" in
    */edid_override) cp "$WORK/app" "\$OUT" ;;
    *) printf '#!/bin/bash\n' > "\$OUT"; chmod +x "\$OUT" ;;
esac
STUB
cat > "$WORK/bin/launchctl" <<'STUB'
#!/bin/bash
# With $HOME/.daemon-stuck the daemon stays loaded and cannot be unloaded
if [ -e "$HOME/.daemon-stuck" ]; then
    [ "$1" = list ] && exit 0
    exit 1
fi
[ "$1" != list ]
STUB
chmod +x "$WORK/bin/clang" "$WORK/bin/launchctl"

DELL_CUSTOM="$REPO/edids/dell-u4025qw.bin"
DELL="$WORK/unit-files/dell.edid"
OTHER="$WORK/unit-files/other.edid"
OTHER_CUSTOM="$WORK/unit-files/other-custom.edid"

new_case() { # name: starts with an empty home folder and no displays
    CASE="$WORK/$1"
    mkdir -p "$CASE/repo/edids" "$CASE/displays" "$CASE/home/.config/edid-override"
    cp "$REPO"/*.sh "$REPO"/*.m "$CASE/repo/"
    INSTALLED="$CASE/home/.config/edid-override"
}

run() { # script and arguments, run inside the current case
    (cd "$CASE/repo" && env HOME="$CASE/home" CFFIXED_USER_HOME="$CASE/home" FAKE_DISPLAYS="$CASE/displays" \
        PATH="$WORK/bin:$PATH" "$@") >"$CASE/out" 2>&1
}

refuses() {
    ! run "$@"
}

new_case migrate-other-monitor
cp "$DELL_CUSTOM" "$INSTALLED/edid.bin"
cp "$OTHER" "$CASE/displays/1.factory"
cp "$DELL_CUSTOM" "$CASE/displays/1.override"
check "migration: installs without arguments" run ./install.sh
check "migration: edid.bin is moved to its monitor ID" cmp -s "$DELL_CUSTOM" "$INSTALLED/edids/10AC0843.bin"
check "migration: edid.bin is gone" [ ! -e "$INSTALLED/edid.bin" ]
check "migration: another monitor gets its own EDID back" [ ! -e "$CASE/displays/1.override" ]
check "migration: the Dell EDID is not applied to it again" [ "$(cat "$CASE/displays/calls")" = "clear 1" ]

new_case migrate-dell
cp "$DELL_CUSTOM" "$INSTALLED/edid.bin"
cp "$DELL" "$CASE/displays/1.factory"
cp "$DELL_CUSTOM" "$CASE/displays/1.override"
cp "$OTHER" "$CASE/displays/2.factory"
cp "$OTHER_CUSTOM" "$CASE/displays/2.override"
check "migration: installs with a Dell connected" run ./install.sh
check "migration: the Dell keeps its custom EDID" cmp -s "$DELL_CUSTOM" "$CASE/displays/1.override"
check "migration: an override from another tool is kept" cmp -s "$OTHER_CUSTOM" "$CASE/displays/2.override"

new_case migrate-invalid
head -c 128 "$DELL_CUSTOM" > "$INSTALLED/edid.bin"
check "migration: an invalid edid.bin doesn't stop the install" run ./install.sh 10AC0843 "$DELL_CUSTOM"
check "migration: an invalid edid.bin is kept as edid.bin.old" [ -e "$INSTALLED/edid.bin.old" ]

new_case migrate-locked
cp "$DELL_CUSTOM" "$INSTALLED/edid.bin"
cp "$DELL" "$CASE/displays/1.factory"
cp "$DELL_CUSTOM" "$CASE/displays/1.override"
touch "$CASE/displays/1.locked"
check "migration: a failed clear stops the install" refuses ./install.sh
check "migration: the error says the override is still active" grep -q "still active after clearing" "$CASE/out"
check "migration: the old file is kept for a retry" cmp -s "$DELL_CUSTOM" "$INSTALLED/edid.bin"
check "migration: no EDID is moved into edids" [ ! -e "$INSTALLED/edids/10AC0843.bin" ]
check "migration: no binaries are installed" [ ! -e "$INSTALLED/edid_override" ]

new_case migrate-unreadable
cp "$DELL_CUSTOM" "$INSTALLED/edid.bin"
cp "$DELL" "$CASE/displays/1.factory"
cp "$DELL_CUSTOM" "$CASE/displays/1.override"
touch "$CASE/displays/1.unreadable"
check "migration: an unreadable display stops the install" refuses ./install.sh
check "migration: the error says the override can't be verified" grep -q "can't be verified" "$CASE/out"
check "migration: the old file is kept" cmp -s "$DELL_CUSTOM" "$INSTALLED/edid.bin"
check "migration: no binaries are installed" [ ! -e "$INSTALLED/edid_override" ]

new_case migrate-corrupt-readback
cp "$DELL_CUSTOM" "$INSTALLED/edid.bin"
cp "$DELL" "$CASE/displays/1.factory"
cp "$DELL_CUSTOM" "$CASE/displays/1.override"
touch "$CASE/displays/1.corrupt"
check "migration: a corrupt readback after clearing stops the install" refuses ./install.sh
check "migration: the error says the override is still active" grep -q "still active after clearing" "$CASE/out"
check "migration: the old file is kept" cmp -s "$DELL_CUSTOM" "$INSTALLED/edid.bin"
check "migration: no binaries are installed" [ ! -e "$INSTALLED/edid_override" ]

new_case migrate-stuck-daemon
cp "$DELL_CUSTOM" "$INSTALLED/edid.bin"
mkdir -p "$CASE/home/Library/LaunchAgents"
touch "$CASE/home/Library/LaunchAgents/com.edid-override.plist" "$CASE/home/.daemon-stuck"
cp "$DELL" "$CASE/displays/1.factory"
cp "$DELL_CUSTOM" "$CASE/displays/1.override"
check "daemon: a daemon that won't stop stops the install" refuses ./install.sh
check "daemon: the error says it is still running" grep -q "still running" "$CASE/out"
check "daemon: the old override is not cleared" [ ! -e "$CASE/displays/calls" ]
check "daemon: the old file is kept" cmp -s "$DELL_CUSTOM" "$INSTALLED/edid.bin"
check "daemon: no binaries are installed" [ ! -e "$INSTALLED/edid_override" ]

new_case two-monitors
cp "$OTHER" "$CASE/displays/1.factory"
cp "$DELL" "$CASE/displays/2.factory"
check "two monitors: install" run ./install.sh 10AC0843 "$DELL_CUSTOM" 10AC9943 "$OTHER_CUSTOM"
check "two monitors: the first gets its own EDID" cmp -s "$OTHER_CUSTOM" "$CASE/displays/1.override"
check "two monitors: the second gets its own EDID" cmp -s "$DELL_CUSTOM" "$CASE/displays/2.override"
check "uninstall works" run ./uninstall.sh
check "uninstall warns that it clears all displays" grep -q "Warning: this clears" "$CASE/out"
check "uninstall clears both displays" [ -z "$(ls "$CASE/displays" | grep override)" ]

new_case dump
cp "$DELL" "$CASE/displays/1.factory"
head -c 128 "$DELL_CUSTOM" > "$CASE/short.bin"
check "installer refuses a truncated file" refuses ./install.sh 10AC0843 "$CASE/short.bin"
check "truncated file is not installed" [ ! -e "$INSTALLED/edids" ]
check "dump saves the EDID" run ./edid_override --dump
check "dump warns that it may not be the factory EDID" grep -q "Warning: this is not the factory EDID if" "$CASE/out"

echo ""
if [ "$FAILED" = 0 ]; then echo "All tests passed"; else echo "Some tests failed"; fi
exit "$FAILED"
