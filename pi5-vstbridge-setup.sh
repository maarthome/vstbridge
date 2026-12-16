#!/usr/bin/env bash
#
# pi5-vstbridge-setup.sh
#
# Set up — and fully reverse — a Wine + FEX / vstbridge environment for running
# Windows VST2/VST3/CLAP plugins on a Raspberry Pi 5 with Debian 13 (trixie) or
# Raspberry Pi OS trixie.
#
# Every change this script makes is marked and individually reversible:
#   * /boot/firmware/config.txt   -> lines fenced by "vstbridge-4k" markers
#   * /etc/security/limits.d/95-vstbridge-rt.conf
#   * apt packages: wine-fex*, vstbridge
#
# Usage:
#   ./pi5-vstbridge-setup.sh check        # read-only report, changes nothing
#   ./pi5-vstbridge-setup.sh baseline     # record a pre-change performance baseline
#   ./pi5-vstbridge-setup.sh enable-4k    # switch to the 4K-page kernel (needs reboot)
#   ./pi5-vstbridge-setup.sh rt-limits    # grant realtime priority to the audio group
#   ./pi5-vstbridge-setup.sh install      # download + install vstbridge aarch64 release
#   ./pi5-vstbridge-setup.sh wine-init    # create the Wine prefix, verify FEX is wired up
#   ./pi5-vstbridge-setup.sh status       # what is currently in place
#
#   ./pi5-vstbridge-setup.sh revert-4k    # back to the 16K kernel (needs reboot)
#   ./pi5-vstbridge-setup.sh revert-rt    # remove the limits file
#   ./pi5-vstbridge-setup.sh uninstall    # purge the packages
#   ./pi5-vstbridge-setup.sh revert-all   # all three, in the right order
#
# Intended for the dev Pi 5. Do not run it on the Zynthian or on a working
# pi-Stomp without a baseline and a way to re-image the card.

set -euo pipefail

REPO="rations/vstbridge"
MARK_BEGIN="# >>> vstbridge-4k >>>"
MARK_END="# <<< vstbridge-4k <<<"
LIMITS_FILE="/etc/security/limits.d/95-vstbridge-rt.conf"
STATE_DIR="${HOME}/.local/state/pi5-vstbridge"

if [ -f /boot/firmware/config.txt ]; then
    CONFIG_TXT=/boot/firmware/config.txt
elif [ -f /boot/config.txt ]; then
    CONFIG_TXT=/boot/config.txt
else
    CONFIG_TXT=""
fi

# ---------------------------------------------------------------- helpers ---

if [ -t 1 ]; then
    B=$'\e[1m'; G=$'\e[32m'; Y=$'\e[33m'; R=$'\e[31m'; N=$'\e[0m'
else
    B=""; G=""; Y=""; R=""; N=""
fi

say()  { printf '%s==>%s %s\n' "$B" "$N" "$*"; }
ok()   { printf '  %s[ ok ]%s %s\n' "$G" "$N" "$*"; }
warn() { printf '  %s[warn]%s %s\n' "$Y" "$N" "$*"; }
die()  { printf '  %s[fail]%s %s\n' "$R" "$N" "$*" >&2; exit 1; }

need_root() {
    [ "$(id -u)" -eq 0 ] || die "this phase needs root: re-run with sudo"
}

# The v8 (4K-page) counterpart of the running 2712 (16K-page) kernel.
v8_release() { uname -r | sed 's/-2712$/-v8/'; }

target_user() {
    # The human behind a sudo invocation, not root.
    printf '%s' "${SUDO_USER:-$(id -un)}"
}

# ------------------------------------------------------------------ check ---

phase_check() {
    local fatal=0

    say "Platform"
    printf '  model       : %s\n' "$(cat /proc/device-tree/model 2>/dev/null | tr -d '\0' || echo unknown)"
    printf '  arch        : %s\n' "$(uname -m)"
    printf '  kernel      : %s\n' "$(uname -r)"
    printf '  os          : %s\n' "$(. /etc/os-release 2>/dev/null && echo "${PRETTY_NAME:-unknown}")"

    [ "$(uname -m)" = aarch64 ] || { warn "not aarch64 — vstbridge's ARM build will not apply"; fatal=1; }

    say "Page size (FEX requires 4096)"
    local ps; ps=$(getconf PAGESIZE)
    if [ "$ps" = 4096 ]; then
        ok "PAGESIZE=$ps"
    else
        warn "PAGESIZE=$ps — FEX will refuse to start; run 'enable-4k' then reboot"
        fatal=1
    fi

    say "4K kernel availability"
    local v8; v8=$(v8_release)
    if [ -f /boot/firmware/kernel8.img ] || [ -f /boot/kernel8.img ]; then
        ok "kernel8.img present"
    else
        warn "kernel8.img missing — install the v8 kernel: apt install linux-image-rpi-v8"
        fatal=1
    fi
    if [ -d "/lib/modules/$v8" ]; then
        ok "module tree /lib/modules/$v8 present"
    elif [ "$(uname -r)" = "$v8" ]; then
        ok "already running the v8 kernel"
    else
        warn "no /lib/modules/$v8 — booting kernel8.img would lose your drivers"
        fatal=1
    fi

    say "Out-of-tree modules"
    if command -v dkms >/dev/null 2>&1 && [ -n "$(dkms status 2>/dev/null)" ]; then
        dkms status | sed 's/^/  /'
        warn "these need rebuilding for the v8 kernel after switching"
    else
        ok "no DKMS modules to rebuild"
    fi

    say "CPU features relevant to FEX"
    local feats; feats=$(grep -m1 '^Features' /proc/cpuinfo 2>/dev/null | cut -d: -f2- || true)
    local f
    for f in atomics lrcpc uscat flagm flagm2 ilrcpc afp; do
        if grep -qw "$f" <<<"$feats"; then
            ok "$f"
        else
            case "$f" in
                atomics|lrcpc) warn "$f MISSING — FEX will be very slow without it" ;;
                uscat)  warn "uscat (FEAT_LSE2) missing — unaligned atomics take a slow path" ;;
                flagm|flagm2) warn "$f missing — extra work per x86 flag-setting op" ;;
                *)      warn "$f missing — minor" ;;
            esac
        fi
    done
    printf '  (Cortex-A76 lacks uscat/flagm/afp by design; expect a real cost multiplier)\n'

    say "Wine synchronisation"
    if [ -e /dev/ntsync ]; then
        ok "/dev/ntsync present"
    elif grep -q '^CONFIG_NTSYNC=' "/boot/config-$(uname -r)" 2>/dev/null; then
        warn "ntsync built but not loaded — try: modprobe ntsync"
    else
        warn "no ntsync in this kernel — wine-staging will fall back to fsync (fine)"
    fi

    say "Realtime limits"
    local rtp ml
    rtp=$(ulimit -Hr 2>/dev/null || echo 0)
    ml=$(ulimit -Hl 2>/dev/null || echo 0)
    printf '  hard rtprio : %s\n  hard memlock: %s\n' "$rtp" "$ml"
    if [ -f "$LIMITS_FILE" ]; then
        ok "$LIMITS_FILE installed"
    else
        warn "no RT limits file — run 'rt-limits' (worth doing for native plugins too)"
    fi

    say "Disk"
    df -h / | sed 's/^/  /'
    printf '  (wine-fex needs roughly 1 GB installed)\n'

    say "Conflicting packages"
    if dpkg -l wine 2>/dev/null | grep -q '^ii'; then
        warn "Debian's 'wine' is installed — it conflicts with wine-fex over /usr/bin/wine"
    else
        ok "no conflicting wine package"
    fi

    echo
    if [ "$fatal" -eq 0 ]; then
        say "${G}Ready.${N} Next: rt-limits, install, wine-init"
    else
        say "${Y}Not ready yet.${N} Address the warnings above first."
    fi
}

# --------------------------------------------------------------- baseline ---

phase_baseline() {
    mkdir -p "$STATE_DIR"
    local out="$STATE_DIR/baseline-$(getconf PAGESIZE)-$(date +%Y%m%d-%H%M%S).txt"
    {
        echo "date      : $(date -Is)"
        echo "pagesize  : $(getconf PAGESIZE)"
        echo "kernel    : $(uname -r)"
        echo "loadavg   : $(cat /proc/loadavg)"
        echo "--- jack ---"
        if command -v jack_cpu_load >/dev/null 2>&1; then
            timeout 10 jack_cpu_load 2>&1 | tail -3
        else
            echo "jack_cpu_load not installed"
        fi
        echo "--- xruns (alsa) ---"
        grep -H . /proc/asound/card*/pcm*/sub*/status 2>/dev/null | tail -20 || echo "none"
    } | tee "$out"
    echo
    ok "written to $out"
    printf '  Run this with your heaviest chain loaded, before and after the switch,\n'
    printf '  and note the DSP%%%% and xrun count from your host UI as well.\n'
}

# --------------------------------------------------------------- 4K kernel ---

phase_enable_4k() {
    need_root
    [ -n "$CONFIG_TXT" ] || die "no config.txt found"

    local v8; v8=$(v8_release)
    [ -f "$(dirname "$CONFIG_TXT")/kernel8.img" ] || die "kernel8.img missing next to $CONFIG_TXT"
    if [ "$(uname -r)" != "$v8" ] && [ ! -d "/lib/modules/$v8" ]; then
        die "/lib/modules/$v8 missing — install linux-image-rpi-v8 first, or you will boot without drivers"
    fi

    if grep -qF "$MARK_BEGIN" "$CONFIG_TXT"; then
        ok "already enabled in $CONFIG_TXT"
    else
        cp -a "$CONFIG_TXT" "${CONFIG_TXT}.bak-$(date +%Y%m%d-%H%M%S)"
        printf '\n%s\n[all]\nkernel=kernel8.img\n%s\n' "$MARK_BEGIN" "$MARK_END" >> "$CONFIG_TXT"
        ok "appended 4K kernel block to $CONFIG_TXT (backup alongside it)"
    fi
    warn "reboot required; verify afterwards with: getconf PAGESIZE   (want 4096)"
    warn "if it comes up wrong you will need another machine to edit the card"
}

phase_revert_4k() {
    need_root
    [ -n "$CONFIG_TXT" ] || die "no config.txt found"

    if grep -qF "$MARK_BEGIN" "$CONFIG_TXT"; then
        cp -a "$CONFIG_TXT" "${CONFIG_TXT}.bak-$(date +%Y%m%d-%H%M%S)"
        sed -i "/$(printf '%s' "$MARK_BEGIN" | sed 's/[][\.*^$/]/\\&/g')/,/$(printf '%s' "$MARK_END" | sed 's/[][\.*^$/]/\\&/g')/d" "$CONFIG_TXT"
        # drop the blank line the block was preceded by, if it is now trailing
        sed -i -e :a -e '/^\n*$/{$d;N;ba' -e '}' "$CONFIG_TXT"
        ok "removed the 4K kernel block from $CONFIG_TXT"
        warn "reboot to return to the 16K kernel"
    else
        ok "nothing to revert in $CONFIG_TXT"
    fi
    grep -n 'kernel8' "$CONFIG_TXT" && warn "a kernel8 line remains — check it is yours, not this script's" || true
}

# ------------------------------------------------------------- RT limits ---

phase_rt_limits() {
    need_root
    local u; u=$(target_user)
    cat > "$LIMITS_FILE" <<'EOF'
# Installed by pi5-vstbridge-setup.sh — safe to delete.
@audio   -   rtprio      95
@audio   -   memlock     unlimited
EOF
    ok "wrote $LIMITS_FILE"
    if id -nG "$u" | grep -qw audio; then
        ok "$u is already in the audio group"
    else
        usermod -aG audio "$u"
        ok "added $u to the audio group"
    fi
    warn "log out and back in (or reboot) for the new limits to apply"
}

phase_revert_rt() {
    need_root
    if [ -f "$LIMITS_FILE" ]; then
        rm -f "$LIMITS_FILE"
        ok "removed $LIMITS_FILE"
    else
        ok "no limits file to remove"
    fi
    printf '  (group membership left alone — remove with: gpasswd -d %s audio)\n' "$(target_user)"
}

# ---------------------------------------------------------------- install ---

phase_install() {
    need_root
    [ "$(uname -m)" = aarch64 ] || die "not aarch64"
    [ "$(getconf PAGESIZE)" = 4096 ] || die "PAGESIZE is $(getconf PAGESIZE) — run enable-4k and reboot first"

    command -v curl >/dev/null || die "curl not installed"

    say "Finding the latest aarch64 release of $REPO"
    local api url asset
    api="https://api.github.com/repos/${REPO}/releases/latest"
    url=$(curl -fsSL "$api" \
        | grep -o '"browser_download_url"[[:space:]]*:[[:space:]]*"[^"]*"' \
        | cut -d'"' -f4 \
        | grep -iE 'aarch64|arm64' \
        | head -1) || true
    [ -n "$url" ] || die "no aarch64 asset found at $api — check the releases page by hand"
    asset=$(basename "$url")
    ok "$asset"

    # Untrusted download: its own fresh directory, nothing executed from inside it.
    local dl; dl=$(mktemp -d /var/tmp/vstbridge-dl.XXXXXX)
    say "Downloading to $dl"
    curl -fL --progress-bar -o "$dl/$asset" "$url"
    sha256sum "$dl/$asset" | sed 's/^/  /'

    say "Extracting"
    case "$asset" in
        *.tar.gz|*.tgz) tar -C "$dl" -xzf "$dl/$asset" ;;
        *.tar.xz)       tar -C "$dl" -xJf "$dl/$asset" ;;
        *.tar)          tar -C "$dl" -xf  "$dl/$asset" ;;
        *) die "unexpected asset type: $asset — extract and install it manually from $dl" ;;
    esac

    say "Debian packages found"
    mapfile -t debs < <(find "$dl" -name '*.deb' -type f | sort)
    if [ "${#debs[@]}" -eq 0 ]; then
        warn "no .deb inside — this release may ship a tarball installer instead:"
        find "$dl" -maxdepth 2 -type f | sed 's/^/  /'
        die "inspect $dl and install by hand"
    fi
    printf '  %s\n' "${debs[@]}"

    if dpkg -l wine 2>/dev/null | grep -q '^ii'; then
        warn "Debian's 'wine' is installed and will be replaced (both own /usr/bin/wine)"
    fi

    # mktemp -d gives 0700 root-only; apt drops to the _apt user to verify local
    # files and warns it cannot read them, then installs unsandboxed. Readable
    # dir, readable files, no warning.
    chmod -R a+rX "$dl"

    say "Installing"
    apt-get update
    apt-get install -y "${debs[@]}"
    ok "installed"
    printf '  Download kept at %s — remove it when you are happy.\n' "$dl"
}

phase_uninstall() {
    need_root
    local pkgs=()
    local p
    for p in vstbridge wine-fex wine-fex-i386 wine-fex-mono; do
        dpkg -l "$p" 2>/dev/null | grep -q '^ii' && pkgs+=("$p")
    done
    if [ "${#pkgs[@]}" -eq 0 ]; then
        ok "nothing installed to remove"
    else
        printf '  removing: %s\n' "${pkgs[*]}"
        apt-get purge -y "${pkgs[@]}"
        apt-get autoremove -y
        ok "purged"
    fi
    printf '  (the Wine prefix at ~/.wine is left alone — delete it yourself if you want)\n'
}

# -------------------------------------------------------------- wine-init ---

phase_wine_init() {
    [ "$(id -u)" -ne 0 ] || die "run this phase as your normal user, not root"
    local wine=/opt/vstbridge/wine/bin/wine
    [ -x "$wine" ] || die "$wine not found — run 'install' first"

    export PATH=/opt/vstbridge/wine/bin:$PATH
    say "Creating the Wine prefix (~/.wine) — this takes a while the first time"
    wineboot -i || warn "wineboot returned non-zero; check the output above"

    say "Emulator registration (want libarm64ecfex.dll and libwow64fex.dll)"
    wine reg query 'HKLM\Software\Microsoft\Wow64\amd64' || true
    wine reg query 'HKLM\Software\Microsoft\Wow64\x86'   || true

    echo
    printf '  Next, prove an x86_64 Windows binary actually runs:\n'
    printf '    download pluginval_Windows.zip from\n'
    printf '    https://github.com/Tracktion/pluginval/releases\n'
    printf '    unzip it into its own directory, then:  wine pluginval.exe\n'
}

# ----------------------------------------------------------------- status ---

phase_status() {
    say "Page size"
    printf '  PAGESIZE=%s  kernel=%s\n' "$(getconf PAGESIZE)" "$(uname -r)"

    say "config.txt"
    if [ -n "$CONFIG_TXT" ] && grep -qF "$MARK_BEGIN" "$CONFIG_TXT"; then
        ok "4K kernel block present in $CONFIG_TXT"
        sed -n "/$(printf '%s' "$MARK_BEGIN" | sed 's/[][\.*^$/]/\\&/g')/,/$(printf '%s' "$MARK_END" | sed 's/[][\.*^$/]/\\&/g')/p" "$CONFIG_TXT" | sed 's/^/    /'
    else
        printf '  no 4K kernel block\n'
    fi

    say "RT limits"
    [ -f "$LIMITS_FILE" ] && ok "$LIMITS_FILE" || printf '  not installed\n'

    say "Packages"
    local p found=0
    for p in vstbridge wine-fex wine-fex-i386 wine-fex-mono; do
        if dpkg -l "$p" 2>/dev/null | grep -q '^ii'; then
            printf '  %-16s %s\n' "$p" "$(dpkg-query -W -f='${Version}' "$p")"
            found=1
        fi
    done
    [ "$found" -eq 1 ] || printf '  none installed\n'

    say "Wine"
    if [ -x /opt/vstbridge/wine/bin/wine ]; then
        ok "/opt/vstbridge/wine/bin/wine"
    else
        printf '  not installed\n'
    fi
    [ -d "$HOME/.wine" ] && ok "prefix ~/.wine exists" || printf '  no ~/.wine prefix yet\n'
}

# -------------------------------------------------------------- revert-all ---

phase_revert_all() {
    need_root
    phase_uninstall
    phase_revert_rt
    phase_revert_4k
    echo
    say "Everything this script installed is gone. Reboot to leave the 4K kernel."
}

# ------------------------------------------------------------------- main ---

usage() {
    sed -n '3,40p' "$0" | sed 's/^# \?//'
    exit 1
}

case "${1:-}" in
    check)       phase_check ;;
    baseline)    phase_baseline ;;
    enable-4k)   phase_enable_4k ;;
    revert-4k)   phase_revert_4k ;;
    rt-limits)   phase_rt_limits ;;
    revert-rt)   phase_revert_rt ;;
    install)     phase_install ;;
    uninstall)   phase_uninstall ;;
    wine-init)   phase_wine_init ;;
    status)      phase_status ;;
    revert-all)  phase_revert_all ;;
    *)           usage ;;
esac
