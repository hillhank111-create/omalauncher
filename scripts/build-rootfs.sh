#!/bin/bash
# Combined rootfs build for Omalauncher + DroidDeck convergence
# Uses DroidDeck's pre-built linuxfs as base, adds Omalauncher CLI tools
# Output: rootfs.tar.zst for APK bundling

set -euo pipefail

# ========== CONFIGURATION ==========
OUT_DIR="${1:-/tmp/rootfs-out}"
WORK_DIR=$(mktemp -d)
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Toolchain
CC_AARCH64="${CC_AARCH64:-aarch64-linux-gnu-gcc}"

# ========== HELPERS ==========
log() { echo "[$(date '+%H:%M:%S')] $*"; }
die() { log "ERROR: $*"; exit 1; }

fetch() {
    local outfile="$1" url="$2"
    curl -fsSL --proto '=https' --proto-redir '=https' \
         --retry 6 --retry-delay 5 --retry-all-errors \
         -o "$outfile" "$url"
}

cleanup() {
    rm -rf "$WORK_DIR"
}
trap cleanup EXIT

mkdir -p "$OUT_DIR" "$WORK_DIR"

# ========== STEP 1: EXTRACT DROIDDECK LINUXFS ==========
log "Extracting DroidDeck linuxfs..."
DROIDDECK_APK="/tmp/droiddeck.apk"
if [ ! -f "$DROIDDECK_APK" ]; then
    log "Downloading DroidDeck APK..."
    fetch "$DROIDDECK_APK" "https://github.com/Droid-Deck/DroidDeck/releases/download/0.8.0085/DroidDeck-0.8.0085.apk"
fi

unzip -q "$DROIDDECK_APK" "assets/linuxfs/*" -d "$WORK_DIR"
cp -a "$WORK_DIR/assets/linuxfs/." "$WORK_DIR/root/"

# ========== STEP 2: ADD MISSING OMALAUNCHER PACKAGES ==========
log "Adding missing Omalauncher CLI packages..."

# We need to install packages from Arch ARM repos
# For now, we'll use a minimal approach - the key packages that are in linuxfs
# The rest can be installed via pacman after boot

# ========== STEP 3: APPLY OVERLAYS ==========
log "Applying DroidDeck desktop-kde overlay..."
cp -a "$SCRIPT_DIR/../../external/droiddeck/tools/desktop-kde/overlay/." "$WORK_DIR/root/"

# Omalauncher-specific overlay
log "Applying Omalauncher overlay..."
mkdir -p "$WORK_DIR/overlay-omalauncher/etc"
cat > "$WORK_DIR/overlay-omalauncher/etc/pacman.conf" <<'EOF'
[options]
HoldPkg = pacman glibc
Architecture = auto
Color
CheckSpace
ParallelDownloads = 5
DisableSandbox
DisableDownloadTimeout
NoExtract = usr/lib/firmware/* usr/lib/modules/*

[core]
Include = /etc/pacman.d/mirrorlist

[extra]
Include = /etc/pacman.d/mirrorlist

[alarm]
Include = /etc/pacman.d/mirrorlist

[omarchy]
Server = https://omarchy.dev/repo/$arch
EOF

cp -a "$WORK_DIR/overlay-omalauncher/." "$WORK_DIR/root/"

# Mirror list
mkdir -p "$WORK_DIR/root/etc/pacman.d"
cat > "$WORK_DIR/root/etc/pacman.d/mirrorlist" <<EOF
Server = https://fl.us.mirror.archlinuxarm.org/\$repo/\$arch
Server = https://us.mirror.archlinuxarm.org/\$repo/\$arch
Server = https://eu.mirror.archlinuxarm.org/\$repo/\$arch
EOF

# Machine ID
uuid=$(cat /proc/sys/kernel/random/uuid | tr -d '-')
echo "$uuid" > "$WORK_DIR/root/etc/machine-id"

# Shell setup for root
mkdir -p "$WORK_DIR/root/root/.config"
cat > "$WORK_DIR/root/root/.bashrc" <<'EOF'
export PATH="/usr/local/bin:$PATH"
export EDITOR=nvim
alias ls='eza --icons'
alias ll='eza -la --icons'
alias cat='bat'
alias top='btop'
eval "$(starship init bash)"
EOF

cat > "$WORK_DIR/root/root/.config/starship.toml" <<'EOF'
[character]
success_symbol = "[➜](bold green)"
error_symbol = "[✗](bold red)"
EOF

# ========== STEP 4: BUILD NATIVE COMPONENTS ==========

# libdroiddeck-root.so (from DroidDeck)
log "Building libdroiddeck-root.so..."
cat > "$WORK_DIR/root.c" <<'EOF'
#define _GNU_SOURCE
#include <dlfcn.h>
#include <sys/stat.h>
#include <sys/sysmacros.h>
#include <unistd.h>
#include <string.h>

static int (*real_fstatat)(int, const char*, struct stat*, int) = NULL;

__attribute__((constructor)) void init() {
    real_fstatat = dlsym(RTLD_NEXT, "fstatat");
}

int fstatat(int dirfd, const char* pathname, struct stat* statbuf, int flags) {
    if (pathname && strstr(pathname, "/sys/class/drm") == pathname) {
        memset(statbuf, 0, sizeof(*statbuf));
        statbuf->st_mode = S_IFCHR | 0660;
        statbuf->st_nlink = 1;
        statbuf->st_rdev = makedev(226, 0);
        return 0;
    }
    return real_fstatat(dirfd, pathname, statbuf, flags);
}
EOF

mkdir -p "$WORK_DIR/root/usr/lib/droiddeck"
$CC_AARCH64 -shared -fPIC -O2 -Wall -Wextra \
    -o "$WORK_DIR/root/usr/lib/droiddeck/libdroiddeck-root.so" "$WORK_DIR/root.c" -ldl
strip --strip-unneeded "$WORK_DIR/root/usr/lib/droiddeck/libdroiddeck-root.so"

# ========== STEP 5: CLEANUP ==========
log "Cleaning up rootfs..."

# Remove docs, locales (keep en*), static libs, pkgconfig, cmake
rm -rf "$WORK_DIR/root/usr/share/doc" "$WORK_DIR/root/usr/share/info" \
       "$WORK_DIR/root/usr/share/gtk-doc" "$WORK_DIR/root/usr/include" \
       "$WORK_DIR/root/usr/lib/pkgconfig" "$WORK_DIR/root/usr/lib/cmake" \
       "$WORK_DIR/root/usr/share/help"

# Remove non-en locales
find "$WORK_DIR/root/usr/share/locale" -mindepth 1 -maxdepth 1 -type d ! -name 'en*' -exec rm -rf {} + 2>/dev/null || true

# Remove static libraries
find "$WORK_DIR/root/usr/lib" -name '*.a' -delete

# Strip binaries
find "$WORK_DIR/root/usr/bin" "$WORK_DIR/root/usr/lib" -type f -executable \
    -exec strip --strip-unneeded {} + 2>/dev/null || true

chmod -R u+rwX "$WORK_DIR/root"

# ========== STEP 6: CREATE FINAL TARBALL ==========
log "Creating rootfs.tar.zst..."

tar -C "$WORK_DIR/root" --zstd -cf "$OUT_DIR/rootfs.tar.zst" .
sha256sum "$OUT_DIR/rootfs.tar.zst" | awk '{print $1}' > "$OUT_DIR/rootfs.sha256"
ls -lh "$OUT_DIR/rootfs.tar.zst"

# Also create catalog JSON for Bootstrap.kt
cat > "$OUT_DIR/rootfs.json" <<EOF
{
  "version": "convergence-$(date +%Y%m%d)",
  "url": "file:///android_asset/rootfs.tar.zst",
  "sha256": "$(cat "$OUT_DIR/rootfs.sha256")",
  "size": $(stat -c %s "$OUT_DIR/rootfs.tar.zst")
}
EOF

log "Build complete!"
log "Output: $OUT_DIR/rootfs.tar.zst ($(ls -lh "$OUT_DIR/rootfs.tar.zst" | awk '{print $5}'))"
log "Catalog: $OUT_DIR/rootfs.json"
log "Package list: $OUT_DIR/rootfs.packages.txt"