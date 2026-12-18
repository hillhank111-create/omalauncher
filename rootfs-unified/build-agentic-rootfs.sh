#!/usr/bin/env bash
# Builds the "agentic rootfs" - a single Arch ARM64 rootfs with:
# - Steam, gamescope, KWin/Plasma (gaming mode)
# - OWL widget runtime, omalauncher-sync (home mode)
# - DroidDeck's native libs (proot hooks, FEX, DXVK, etc.)
# - Agent tools (mise, node, python, rust, etc.)
# - Distrobox/podman for containers
# Output: agentic-rootfs.tar.zst + catalog.json

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
WORK_DIR="${WORK_DIR:-$(mktemp -d)}"
OUT_DIR="${OUT_DIR:-$SCRIPT_DIR/out}"
VERSION="${VERSION:-agentic-$(date +%Y.%m.%d)}"

# DroidDeck APK path (for extracting native libs)
DROIDDECK_APK="${DROIDDECK_APK:-$ROOT_DIR/../DroidDeck-main/app/build/outputs/apk/release/app-release.apk}"

echo "=== Building Agentic Rootfs v$VERSION ==="
echo "Work dir: $WORK_DIR"
echo "Output dir: $OUT_DIR"
echo "DroidDeck APK: $DROIDDECK_APK"

mkdir -p "$OUT_DIR"
mkdir -p "$WORK_DIR"

# Check for required tools
for tool in pacstrap tar zstd curl jq qemu-aarch64-static; do
    if ! command -v "$tool" &>/dev/null; then
        echo "Missing required tool: $tool"
        echo "Install: arch-install-scripts, tar, zstd, curl, jq, qemu-user-static"
        exit 1
    fi
done

ROOTFS="$WORK_DIR/rootfs"
mkdir -p "$ROOTFS"

# ============================================================
# STEP 1: Bootstrap base Arch Linux ARM64 (cross-compile on x86_64)
# ============================================================
echo "=== Step 1: Bootstrapping Arch Linux ARM64 ==="

# Create ARM64 pacman.conf
cat > "$WORK_DIR/pacman-aarch64.conf" <<'PACMAN_EOF'
[options]
Architecture = aarch64
CacheDir = /var/cache/pacman/pkg/
Color
ParallelDownloads = 5

[core]
Include = /etc/pacman.d/mirrorlist

[extra]
Include = /etc/pacman.d/mirrorlist

[alarm]
Include = /etc/pacman.d/mirrorlist

[aur]
Include = /etc/pacman.d/mirrorlist
PACMAN_EOF

# Create ARM64 mirrorlist (Arch Linux ARM)
cat > "$WORK_DIR/mirrorlist-aarch64" <<'MIRROR_EOF'
Server = http://mirror.archlinuxarm.org/$arch/$repo
Server = http://us.mirror.archlinuxarm.org/$arch/$repo
Server = http://eu.mirror.archlinuxarm.org/$arch/$repo
Server = http://asia.mirror.archlinuxarm.org/$arch/$repo
MIRROR_EOF

mkdir -p "$ROOTFS/etc/pacman.d"
cp "$WORK_DIR/mirrorlist-aarch64" "$ROOTFS/etc/pacman.d/mirrorlist"

# Bootstrap with ARM64 config
pacstrap -c -G -M -C "$WORK_DIR/pacman-aarch64.conf" "$ROOTFS" \
    base base-devel \
    linux-api-headers glibc gcc-libs binutils \
    findutils grep sed gawk bash coreutils util-linux \
    systemd-libs systemd-sysvcompat pacman \
    archlinuxarm-keyring ca-certificates ca-certificates-utils \
    openssl gnutls libcurl curl wget git rsync tar gzip bzip2 xz zstd \
    unzip p7zip jq less vim nano htop btop man-db man-pages which \
    sudo polkit dbus dbus-broker systemd udev kbd kmod hwdata pciutils usbutils

# ============================================================
# STEP 2: Install all packages for home + gaming mode
# ============================================================
echo "=== Step 2: Installing home + gaming packages ==="

# Wayland / Graphics
pacstrap -c -G -M -C "$WORK_DIR/pacman-aarch64.conf" "$ROOTFS" \
    wayland wayland-protocols wayland-utils \
    libdrm mesa mesa-demos vulkan-icd-loader vulkan-headers vulkan-tools \
    glslang spirv-tools shaderc libglvnd egl-wayland \
    libva libva-mesa-driver mesa-vdpau \
    vulkan-radeon vulkan-intel vulkan-nouveau vulkan-swrast vulkan-mesa-layers

# Gaming: Steam, gamescope, Wine/Proton stack
pacstrap -c -G -M -C "$WORK_DIR/pacman-aarch64.conf" "$ROOTFS" \
    gamescope steam steam-native-runtime \
    dxvk vkd3d vkd3d-proton \
    lib32-vulkan-icd-loader lib32-mesa lib32-gcc-libs lib32-glibc lib32-libdrm \
    lib32-libva lib32-libva-mesa-driver \
    lib32-vulkan-radeon lib32-vulkan-intel lib32-vulkan-nouveau lib32-vulkan-swrast \
    gamemode lib32-gamemode mangohud lib32-mangohud

# Flatpak / Containers
pacstrap -c -G -M -C "$WORK_DIR/pacman-aarch64.conf" "$ROOTFS" \
    flatpak flatpak-builder ostree bubblewrap \
    xdg-desktop-portal xdg-desktop-portal-gtk xdg-desktop-portal-wlr \
    xdg-desktop-portal-kde libfuse2 fuse3

# Audio: PipeWire + Android sinks (built separately)
pacstrap -c -G -M -C "$WORK_DIR/pacman-aarch64.conf" "$ROOTFS" \
    pipewire pipewire-audio pipewire-pulse pipewire-jack wireplumber \
    libpipewire gst-plugin-pipewire pavucontrol pamixer \
    alsa-utils alsa-plugins alsa-lib lib32-alsa-lib lib32-alsa-plugins

# Python / Agent Runtime
pacstrap -c -G -M -C "$WORK_DIR/pacman-aarch64.conf" "$ROOTFS" \
    python python-pip python-virtualenv python-setuptools python-wheel \
    python-requests python-websocket-client python-pyyaml python-toml \
    python-jsonschema python-aiohttp python-asyncssh python-cryptography python-pillow \
    nodejs npm deno bun \
    go rustup cargo

# OWL Widget Runtime deps
pacstrap -c -G -M -C "$WORK_DIR/pacman-aarch64.conf" "$ROOTFS" \
    webkit2gtk gtk3 gtk4 libadwaita libsoup3 libxml2 libxslt \
    icu harfbuzz freetype2 fontconfig cairo pango gdk-pixbuf2 graphene librsvg

# Device Sync (omalauncher-sync)
pacstrap -c -G -M -C "$WORK_DIR/pacman-aarch64.conf" "$ROOTFS" \
    openssh rsync qrencode avahi nss-mdns sshpass inotify-tools jq bash-completion

# Fonts
pacstrap -c -G -M -C "$WORK_DIR/pacman-aarch64.conf" "$ROOTFS" \
    noto-fonts noto-fonts-cjk noto-fonts-emoji noto-fonts-extra \
    ttf-dejavu ttf-liberation ttf-ubuntu-font-family ttf-jetbrains-mono ttf-nerd-fonts-symbols

# Development Tools (for agents)
pacstrap -c -G -M -C "$WORK_DIR/pacman-aarch64.conf" "$ROOTFS" \
    github-cli ripgrep fd fzf bat eza delta lazygit lazydocker \
    mise direnv shellcheck shfmt stylua prettier biome \
    typescript tsx pyright ruff lua-language-server \
    vscode-langservers-extracted yaml-language-server \
    dockerfile-language-server bash-language-server vim-language-server

# Terminal / Shell
pacstrap -c -G -M -C "$WORK_DIR/pacman-aarch64.conf" "$ROOTFS" \
    foot foot-terminfo fish zsh starship tmux screen neovim micro helix

# System Monitoring
pacstrap -c -G -M -C "$WORK_DIR/pacman-aarch64.conf" "$ROOTFS" \
    btop iotop iftop nethogs powertop turbostat stress-ng sysstat lm_sensors \
    radeontop intel-gpu-tools nvtop

# Archive / Compression
pacstrap -c -G -M -C "$WORK_DIR/pacman-aarch64.conf" "$ROOTFS" \
    lz4 lzop unrar cpio rpm2cpio dtrx

# Crypto / Security
pacstrap -c -G -M -C "$WORK_DIR/pacman-aarch64.conf" "$ROOTFS" \
    gnupg age sops pass pwgen keepassxc libsecret gnome-keyring

# Bluetooth
pacstrap -c -G -M -C "$WORK_DIR/pacman-aarch64.conf" "$ROOTFS" \
    bluez bluez-utils bluez-hid2hci bluez-plugins bluez-libs blueman

# Power Management
pacstrap -c -G -M -C "$WORK_DIR/pacman-aarch64.conf" "$ROOTFS" \
    upower acpid tlp tlp-rdw thermald cpupower

# Network
pacstrap -c -G -M -C "$WORK_DIR/pacman-aarch64.conf" "$ROOTFS" \
    networkmanager networkmanager-openrc iwd dhcpcd dnsmasq openresolv \
    iproute2 iptables nftables firewalld

# ============================================================
# STEP 3: Configure system in chroot (using qemu-aarch64-static)
# ============================================================
echo "=== Step 3: Configuring system in chroot ==="

# Copy qemu for ARM64 emulation
cp /usr/bin/qemu-aarch64-static "$ROOTFS/usr/bin/"

# Chroot configuration script
cat > "$WORK_DIR/configure-rootfs.sh" <<'CHROOT_EOF'
#!/bin/bash
set -euo pipefail

# Enable systemd services
systemctl enable systemd-networkd systemd-resolved dbus-broker

# Enable NetworkManager
systemctl enable NetworkManager

# Enable bluetooth
systemctl enable bluetooth

# Enable flatpak
flatpak remote-add --if-not-exists flathub https://flathub.org/repo/flathub.flatpakrepo

# Set up locale
echo "en_US.UTF-8 UTF-8" > /etc/locale.gen
locale-gen
echo "LANG=en_US.UTF-8" > /etc/locale.conf

# Set up hostname
echo "omadeck" > /etc/hostname
cat > /etc/hosts <<EOF
127.0.0.1 localhost
::1 localhost
127.0.1.1 omadeck.localdomain omadeck
EOF

# Create root user password (empty for now)
echo "root:" | chpasswd -e

# Set up sudo for root (no password)
echo "root ALL=(ALL) NOPASSWD: ALL" > /etc/sudoers.d/root

# Set up pacman for parallel downloads
sed -i 's/^#ParallelDownloads = 5/ParallelDownloads = 10/' /etc/pacman.conf
sed -i 's/^#Color/Color/' /etc/pacman.conf
sed -i 's/^#VerbosePkgLists/VerbosePkgLists/' /etc/pacman.conf

# Enable multilib for 32-bit support (Steam, Wine)
sed -i '/^#\[multilib\]/,/^#Include = \/etc\/pacman.d\/mirrorlist/ s/^#//' /etc/pacman.conf

# Update and install multilib packages
pacman -Sy --noconfirm

# Install Steam native runtime dependencies
pacman -S --noconfirm lib32-gcc-libs lib32-glibc lib32-mesa lib32-vulkan-icd-loader

# Set up gamescope session
mkdir -p /usr/share/wayland-sessions
cat > /usr/share/wayland-sessions/gamescope.desktop <<EOF
[Desktop Entry]
Name=Gamescope
Comment=Steam Deck gaming session
Exec=gamescope -W 1280 -H 720 -r -f -- steam -gamepadui
Type=Application
DesktopNames=gamescope
EOF

# Set up KWin/Plasma session (for desktop mode)
cat > /usr/share/wayland-sessions/plasma.desktop <<EOF
[Desktop Entry]
Name=Plasma (Wayland)
Comment=KDE Plasma Desktop
Exec=/usr/bin/startplasma-wayland
Type=Application
DesktopNames=KDE
EOF

# Configure Flatpak for system-wide installs
flatpak --system remote-add --if-not-exists flathub https://flathub.org/repo/flathub.flatpakrepo

# Set up Distrobox/Podman
systemctl enable podman.socket

# Create omadeck user (for non-root operations)
useradd -m -G wheel,video,render,input,audio -s /bin/bash omadeck 2>/dev/null || true
echo "omadeck:" | chpasswd -e
echo "omadeck ALL=(ALL) NOPASSWD: ALL" > /etc/sudoers.d/omadeck

# Set up omalauncher directories
mkdir -p /root/.config/omalauncher/widgets
mkdir -p /root/.config/omalauncher/style
mkdir -p /root/.config/omalauncher/home
mkdir -p /root/.config/omarchy/themes
mkdir -p /root/.config/omarchy/backgrounds
mkdir -p /root/.local/share/omarchy
mkdir -p /root/.local/share/applications
mkdir -p /var/lib/omalauncher-link

# Set up droiddeck directories
mkdir -p /usr/local/lib/droiddeck
mkdir -p /usr/local/lib/droiddeck-pipewire
mkdir -p /usr/local/lib/mangoapp
mkdir -p /usr/local/lib/droiddeck-xclipse
mkdir -p /usr/local/lib/droiddeck-vr
mkdir -p /usr/local/lib/droiddeck-gpuload
mkdir -p /usr/local/lib/droiddeck-xbox
mkdir -p /usr/local/lib/droiddeck-comet
mkdir -p /usr/local/lib/droiddeck-ubisoft
mkdir -p /usr/local/lib/droiddeck-rockstar
mkdir -p /usr/local/lib/droiddeck-epic
mkdir -p /usr/local/lib/droiddeck-msitools
mkdir -p /usr/local/lib/droiddeck-uruntime
mkdir -p /root/.local/share/flatpak
mkdir -p /var/lib/flatpak

# Clean up qemu
rm -f /usr/bin/qemu-aarch64-static

echo "Chroot configuration complete"
CHROOT_EOF

chmod +x "$WORK_DIR/configure-rootfs.sh"

# Run chroot configuration
arch-chroot "$ROOTFS" /bin/bash "$WORK_DIR/configure-rootfs.sh"

# Remove qemu
rm -f "$ROOTFS/usr/bin/qemu-aarch64-static"

# ============================================================
# STEP 4: Inject DroidDeck native libraries
# ============================================================
echo "=== Step 4: Injecting DroidDeck native libraries ==="

if [[ -f "$DROIDDECK_APK" ]]; then
    echo "Extracting native libs from DroidDeck APK..."
    mkdir -p "$WORK_DIR/droiddeck-libs"
    unzip -q -o "$DROIDDECK_APK" "lib/arm64-v8a/*.so" -d "$WORK_DIR/droiddeck-libs"
    
    # Copy all arm64-v8a libs to rootfs
    for lib in "$WORK_DIR/droiddeck-libs/lib/arm64-v8a"/*.so; do
        cp "$lib" "$ROOTFS/usr/lib/$(basename "$lib")"
        echo "  Injected: $(basename "$lib")"
    done
    
    # Also copy x86_64 and i386 libs for FEX/Box64
    mkdir -p "$ROOTFS/usr/lib/x86_64-linux-gnu" "$ROOTFS/usr/lib/i386-linux-gnu"
    unzip -q -o "$DROIDDECK_APK" "lib/x86_64/*.so" -d "$WORK_DIR/droiddeck-libs" 2>/dev/null || true
    unzip -q -o "$DROIDDECK_APK" "lib/i386/*.so" -d "$WORK_DIR/droiddeck-libs" 2>/dev/null || true
    
    for lib in "$WORK_DIR/droiddeck-libs/lib/x86_64"/*.so; do
        [[ -f "$lib" ]] && cp "$lib" "$ROOTFS/usr/lib/x86_64-linux-gnu/$(basename "$lib")"
    done
    for lib in "$WORK_DIR/droiddeck-libs/lib/i386"/*.so; do
        [[ -f "$lib" ]] && cp "$lib" "$ROOTFS/usr/lib/i386-linux-gnu/$(basename "$lib")"
    done
else
    echo "WARNING: DroidDeck APK not found at $DROIDDECK_APK"
    echo "Native libs will be missing. Build DroidDeck first or set DROIDDECK_APK."
fi

# Also build/install Omalauncher's proot from source
echo "Building Omalauncher's patched proot..."
"$ROOT_DIR/scripts/fetch-proot.sh"
cp "$ROOT_DIR/app/src/main/jniLibs/arm64-v8a/libproot.so" "$ROOTFS/usr/lib/libproot.so"
cp "$ROOT_DIR/app/src/main/jniLibs/arm64-v8a/libproot-loader.so" "$ROOTFS/usr/lib/libproot-loader.so"
cp "$ROOT_DIR/app/src/main/jniLibs/arm64-v8a/libtalloc.so" "$ROOTFS/usr/lib/libtalloc.so"
cp "$ROOT_DIR/app/src/main/jniLibs/arm64-v8a/libandroid-shmem.so" "$ROOTFS/usr/lib/libandroid-shmem.so"
cp "$ROOT_DIR/app/src/main/jniLibs/arm64-v8a/libfastpath.so" "$ROOTFS/usr/local/lib/libfastpath.so"
ln -sf /usr/lib/libproot.so "$ROOTFS/usr/bin/proot"

# ============================================================
# STEP 5: Install OWL compiler
# ============================================================
echo "=== Step 5: Installing OWL compiler ==="
mkdir -p "$ROOTFS/usr/local/share/owl"
cp "$ROOT_DIR/owl/build/libs/owl.jar" "$ROOTFS/usr/local/share/owl/owl.jar"
cat > "$ROOTFS/usr/local/bin/owl" <<'EOF'
#!/bin/bash
exec java -jar /usr/local/share/owl/owl.jar "$@"
EOF
chmod +x "$ROOTFS/usr/local/bin/owl"

# ============================================================
# STEP 6: Setup bwrap-shim
# ============================================================
echo "=== Step 6: Setting up bwrap-shim ==="
mkdir -p "$ROOTFS/usr/local/bin"
cp "$ROOT_DIR/app/src/main/assets/bwrap-shim.sh" "$ROOTFS/usr/local/bin/bwrap"
chmod +x "$ROOTFS/usr/local/bin/bwrap"

# ============================================================
# STEP 7: Setup omadeck-update (agentic update tool)
# ============================================================
echo "=== Step 7: Setting up omadeck-update ==="
cat > "$ROOTFS/usr/local/bin/omadeck-update" <<'UPDATESCRIPT'
#!/bin/bash
# omadeck-update: Agentic rootfs update tool
# Agents can call this to check/download/apply rootfs updates

set -euo pipefail

CATALOG_URL="https://raw.githubusercontent.com/omadeck/agentic-rootfs/main/catalog.json"
ROOTFS_DIR="/omadeck-rootfs"
STATE_DIR="/var/lib/omadeck-update"
CURRENT_VERSION_FILE="$STATE_DIR/version"
DOWNLOAD_DIR="$STATE_DIR/downloads"

mkdir -p "$STATE_DIR" "$DOWNLOAD_DIR"

usage() {
    cat <<EOF
usage: omadeck-update <command>

Commands:
  check              Check for updates, print available version
  download [version] Download update (latest if version not specified)
  apply <version>    Apply downloaded update (atomic swap)
  status             Show current version and pending updates
  rollback           Rollback to previous version
  hooks              List available pre/post update hooks

Environment:
  OMADECK_UPDATE_CATALOG  Override catalog URL
  OMADECK_UPDATE_HOOKS    Directory for pre/post update hooks
EOF
}

get_catalog() {
    local url="${OMADECK_UPDATE_CATALOG:-$CATALOG_URL}"
    curl -fsSL --max-time 30 "$url"
}

current_version() {
    [[ -f "$CURRENT_VERSION_FILE" ]] && cat "$CURRENT_VERSION_FILE" || echo "unknown"
}

cmd_check() {
    local catalog
    catalog=$(get_catalog) || { echo "Failed to fetch catalog" >&2; return 1; }
    local latest_version
    latest_version=$(echo "$catalog" | jq -r '.latest.version')
    local latest_sha256
    latest_sha256=$(echo "$catalog" | jq -r '.latest.sha256')
    local latest_url
    latest_url=$(echo "$catalog" | jq -r '.latest.url')
    local current
    current=$(current_version)
    echo "Current: $current"
    echo "Latest:  $latest_version"
    echo "SHA256:  $latest_sha256"
    echo "URL:     $latest_url"
    if [[ "$current" != "$latest_version" && "$current" != "unknown" ]]; then
        echo "UPDATE_AVAILABLE"
        return 0
    elif [[ "$current" == "unknown" ]]; then
        echo "NOT_INSTALLED"
        return 0
    else
        echo "UP_TO_DATE"
        return 1
    fi
}

cmd_download() {
    local version="${1:-}"
    local catalog
    catalog=$(get_catalog) || return 1
    if [[ -z "$version" ]]; then
        version=$(echo "$catalog" | jq -r '.latest.version')
    fi
    local entry
    entry=$(echo "$catalog" | jq -c --arg v "$version" '.versions[] | select(.version == $v)')
    if [[ -z "$entry" ]]; then
        echo "Version $version not found in catalog" >&2
        return 1
    fi
    local url sha256 size
    url=$(echo "$entry" | jq -r '.url')
    sha256=$(echo "$entry" | jq -r '.sha256')
    size=$(echo "$entry" | jq -r '.size')
    local outfile="$DOWNLOAD_DIR/rootfs-$version.tar.zst"
    if [[ -f "$outfile" ]]; then
        local existing_sha256
        existing_sha256=$(sha256sum "$outfile" | cut -d' ' -f1)
        if [[ "$existing_sha256" == "$sha256" ]]; then
            echo "Already downloaded: $outfile"
            return 0
        fi
        echo "Checksum mismatch, re-downloading..."
    fi
    echo "Downloading $version ($size bytes)..."
    curl -fsSL --retry 3 --retry-delay 5 -o "$outfile.part" "$url"
    local actual_sha256
    actual_sha256=$(sha256sum "$outfile.part" | cut -d' ' -f1)
    if [[ "$actual_sha256" != "$sha256" ]]; then
        echo "SHA256 mismatch! Expected $sha256, got $actual_sha256" >&2
        rm -f "$outfile.part"
        return 1
    fi
    mv "$outfile.part" "$outfile"
    echo "Downloaded: $outfile"
}

cmd_apply() {
    local version="${1:-}"
    if [[ -z "$version" ]]; then
        echo "Version required" >&2
        return 1
    fi
    local archive="$DOWNLOAD_DIR/rootfs-$version.tar.zst"
    if [[ ! -f "$archive" ]]; then
        echo "Archive not found: $archive (run 'download $version' first)" >&2
        return 1
    fi
    # Run pre-update hooks
    run_hooks "pre-update" "$version"
    # Atomic swap
    local rootfs="/omadeck-rootfs"
    local staging="/omadeck-rootfs.new"
    local old="/omadeck-rootfs.old"
    echo "Extracting to $staging..."
    rm -rf "$staging"
    mkdir -p "$staging"
    zstd -dc "$archive" | tar -xf - -C "$staging"
    echo "Swapping rootfs..."
    carry_user_data "$rootfs" "$staging"
    if [[ -d "$rootfs" ]]; then
        mv "$rootfs" "$old"
    fi
    mv "$staging" "$rootfs"
    echo "$version" > "$CURRENT_VERSION_FILE"
    rm -rf "$old"
    run_hooks "post-update" "$version"
    echo "Update to $version applied successfully"
}

carry_user_data() {
    local old_root="$1"
    local new_root="$2"
    local carry_paths=(
        "root/.config/omalauncher"
        "root/.config/omarchy"
        "root/.config/droiddeck"
        "root/.local/share/omarchy"
        "root/.local/share/flatpak"
        "var/lib/flatpak"
        "var/lib/omalauncher-link"
        "etc/ssh"
        "root/.ssh"
        "root/.gitconfig"
        "root/.bashrc"
        "root/.profile"
        "home/omadeck"
    )
    for rel in "${carry_paths[@]}"; do
        local src="$old_root/$rel"
        local dst="$new_root/$rel"
        if [[ -e "$src" ]]; then
            mkdir -p "$(dirname "$dst")"
            cp -a "$src" "$dst"
        fi
    done
}

run_hooks() {
    local phase="$1"
    local version="$2"
    local hooks_dir="${OMADECK_UPDATE_HOOKS:-/usr/local/share/omadeck/hooks}"
    if [[ -d "$hooks_dir/$phase" ]]; then
        for hook in "$hooks_dir/$phase"/*; do
            [[ -x "$hook" ]] || continue
            echo "Running $phase hook: $(basename "$hook")"
            "$hook" "$version" "$phase" || echo "Hook failed: $hook" >&2
        done
    fi
}

cmd_status() {
    echo "omadeck rootfs status"
    echo "===================="
    echo "Version: $(current_version)"
    echo "Rootfs:  /omadeck-rootfs"
    echo "State:   $STATE_DIR"
    if [[ -d "$DOWNLOAD_DIR" ]]; then
        echo "Downloaded updates:"
        ls -la "$DOWNLOAD_DIR"/rootfs-*.tar.zst 2>/dev/null | sed 's/^/  /' || echo "  (none)"
    fi
}

cmd_rollback() {
    local current
    current=$(current_version)
    echo "Current version: $current"
    echo "Rollback requires previous version tracking - not implemented yet"
}

cmd_hooks() {
    local hooks_dir="${OMADECK_UPDATE_HOOKS:-/usr/local/share/omadeck/hooks}"
    echo "Available hooks:"
    for phase in pre-update post-update; do
        if [[ -d "$hooks_dir/$phase" ]]; then
            echo "  $phase:"
            for hook in "$hooks_dir/$phase"/*; do
                [[ -x "$hook" ]] && echo "    $(basename "$hook")"
            done
        fi
    done
}

case "${1:-}" in
    check) cmd_check ;;
    download) cmd_download "${2:-}" ;;
    apply) cmd_apply "${2:-}" ;;
    status) cmd_status ;;
    rollback) cmd_rollback ;;
    hooks) cmd_hooks ;;
    *) usage; exit 1 ;;
esac
UPDATESCRIPT
chmod +x "$ROOTFS/usr/local/bin/omadeck-update"

# Create hook directories and example hooks
mkdir -p "$ROOTFS/usr/local/share/omadeck/hooks/pre-update"
mkdir -p "$ROOTFS/usr/local/share/omadeck/hooks/post-update"

cat > "$ROOTFS/usr/local/share/omadeck/hooks/pre-update/notify-agents" <<'HOOK'
#!/bin/bash
VERSION="$1"
PHASE="$2"
echo "[$PHASE] Rootfs update to $VERSION starting - notifying agents..."
logger -t omadeck-update "Pre-update: notifying agents of update to $VERSION"
# Could write to agent inbox, send signal, etc.
HOOK
chmod +x "$ROOTFS/usr/local/share/omadeck/hooks/pre-update/notify-agents"

cat > "$ROOTFS/usr/local/share/omadeck/hooks/post-update/restart-agents" <<'HOOK'
#!/bin/bash
VERSION="$1"
PHASE="$2"
echo "[$PHASE] Rootfs update to $VERSION complete - restarting agents..."
logger -t omadeck-update "Post-update: restarting agents after update to $VERSION"
HOOK
chmod +x "$ROOTFS/usr/local/share/omadeck/hooks/post-update/restart-agents"

# ============================================================
# STEP 8: Create version file
# ============================================================
echo "=== Step 8: Creating version file ==="
echo "$VERSION" > "$ROOTFS/etc/omadeck-rootfs-version"

# ============================================================
# STEP 9: Cleanup to reduce size
# ============================================================
echo "=== Step 9: Cleaning up ==="
rm -rf "$ROOTFS/usr/share/man" "$ROOTFS/usr/share/doc" "$ROOTFS/usr/share/info"
# Keep only en_US and en_GB locales
find "$ROOTFS/usr/share/locale" -mindepth 1 -maxdepth 1 -type d ! -name 'en_*' -exec rm -rf {} + 2>/dev/null || true
# Remove firmware (loaded from host)
rm -rf "$ROOTFS/usr/lib/firmware" 2>/dev/null || true
# Remove kernel modules (provided by host)
rm -rf "$ROOTFS/usr/lib/modules" 2>/dev/null || true
# Remove pacman cache
rm -rf "$ROOTFS/var/cache/pacman/pkg"/* 2>/dev/null || true
# Remove temp files
rm -rf "$ROOTFS/tmp"/* "$ROOTFS/var/tmp"/* 2>/dev/null || true

# ============================================================
# STEP 10: Package rootfs
# ============================================================
echo "=== Step 10: Packaging rootfs ==="
ARCHIVE="$OUT_DIR/agentic-rootfs-$VERSION.tar.zst"
cd "$ROOTFS"
tar -cf - --sort=name --owner=0 --group=0 --mtime="@0" . | zstd -19 -T0 -c > "$ARCHIVE"

# Compute SHA256 and size
SHA256=$(sha256sum "$ARCHIVE" | cut -d' ' -f1)
SIZE=$(stat -c%s "$ARCHIVE")

echo ""
echo "=== BUILD COMPLETE ==="
echo "Archive: $ARCHIVE"
echo "SHA256:  $SHA256"
echo "Size:    $SIZE bytes ($(numfmt --to=iec $SIZE))"

# Create catalog entry
CATALOG_ENTRY=$(cat <<EOF
{
  "version": "$VERSION",
  "date": "$(date -u +%Y-%m-%d)",
  "base": "archlinux",
  "architecture": "aarch64",
  "url": "https://github.com/omadeck/agentic-rootfs/releases/download/v$VERSION/agentic-rootfs-$VERSION.tar.zst",
  "sha256": "$SHA256",
  "size": $SIZE
}
EOF
)

echo "$CATALOG_ENTRY" > "$OUT_DIR/catalog-entry.json"

# Create full catalog.json (if first version)
if [[ ! -f "$OUT_DIR/catalog.json" ]]; then
    cat > "$OUT_DIR/catalog.json" <<EOF
{
  "latest": $CATALOG_ENTRY,
  "versions": [$CATALOG_ENTRY]
}
EOF
else
    # Update existing catalog (would need jq manipulation)
    echo "Existing catalog found - manually merge catalog-entry.json"
fi

echo ""
echo "=== NEXT STEPS ==="
echo "1. Create GitHub release with tag v$VERSION"
echo "2. Upload $ARCHIVE to the release"
echo "3. Update catalog.json with the new entry"
echo "4. Host catalog.json at: https://raw.githubusercontent.com/omadeck/agentic-rootfs/main/catalog.json"
echo ""
echo "Then in omalauncher's LinuxRuntime.java, change:"
echo "  private static final String CATALOG_URL ="
echo "      \"https://raw.githubusercontent.com/omadeck/agentic-rootfs/main/catalog.json\";"
echo ""
echo "Agents can then use: omadeck-update check/download/apply"