#!/usr/bin/env bash
# Builds the unified omadeck rootfs (Arch Linux base + home + gaming packages)
# Output: rootfs.tar.zst and rootfs-build.json with SHA256

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
WORK_DIR="${WORK_DIR:-$(mktemp -d)}"
OUT_DIR="${OUT_DIR:-$SCRIPT_DIR/out}"

echo "Work dir: $WORK_DIR"
echo "Output dir: $OUT_DIR"

mkdir -p "$OUT_DIR"
mkdir -p "$WORK_DIR"

# Parse rootfs-build.json for version info
VERSION=$(jq -r .version "$SCRIPT_DIR/rootfs-build.json")
BASE=$(jq -r .base "$SCRIPT_DIR/rootfs-build.json")
ARCH=$(jq -r .architecture "$SCRIPT_DIR/rootfs-build.json")

echo "Building omadeck rootfs v$VERSION ($BASE $ARCH)"

# Install arch-install-scripts if needed (for pacstrap)
if ! command -v pacstrap &>/dev/null; then
    echo "Installing arch-install-scripts..."
    if command -v apt &>/dev/null; then
        apt update && apt install -y arch-install-scripts
    elif command -v pacman &>/dev/null; then
        pacman -Sy --noconfirm arch-install-scripts
    elif command -v dnf &>/dev/null; then
        dnf install -y arch-install-scripts
    else
        echo "Cannot install arch-install-scripts automatically"
        exit 1
    fi
fi

# Create rootfs directory
ROOTFS="$WORK_DIR/rootfs"
mkdir -p "$ROOTFS"

# 1. Bootstrap base Arch Linux
echo "=== Bootstrapping base Arch Linux ==="
pacstrap -c -G -M "$ROOTFS" base base-devel

# 2. Install all packages from rootfs-packages.txt
echo "=== Installing packages ==="
PACKAGES=$(grep -v '^#' "$SCRIPT_DIR/rootfs-packages.txt" | grep -v '^$' | tr '\n' ' ')
pacstrap -c -G -M "$ROOTFS" $PACKAGES

# 3. Custom build steps
echo "=== Running custom build steps ==="

# 3a. Install proot (custom build from Omalauncher)
echo "--- Installing proot ---"
"$ROOT_DIR/scripts/fetch-proot.sh"
cp "$ROOT_DIR/app/src/main/jniLibs/arm64-v8a/libproot.so" "$ROOTFS/usr/lib/libproot.so"
cp "$ROOT_DIR/app/src/main/jniLibs/arm64-v8a/libproot-loader.so" "$ROOTFS/usr/lib/libproot-loader.so"
cp "$ROOT_DIR/app/src/main/jniLibs/arm64-v8a/libtalloc.so" "$ROOTFS/usr/lib/libtalloc.so"
cp "$ROOT_DIR/app/src/main/jniLibs/arm64-v8a/libandroid-shmem.so" "$ROOTFS/usr/lib/libandroid-shmem.so"
cp "$ROOT_DIR/app/src/main/jniLibs/arm64-v8a/libfastpath.so" "$ROOTFS/usr/local/lib/libfastpath.so"
ln -sf /usr/lib/libproot.so "$ROOTFS/usr/bin/proot"

# 3b. Install OWL compiler (pre-built)
echo "--- Installing OWL compiler ---"
mkdir -p "$ROOTFS/usr/local/bin"
mkdir -p "$ROOTFS/usr/local/share/owl"
cp "$ROOT_DIR/owl/build/libs/owl.jar" "$ROOTFS/usr/local/share/owl/owl.jar"
cat > "$ROOTFS/usr/local/bin/owl" <<'EOF'
#!/bin/bash
exec java -jar /usr/local/share/owl/owl.jar "$@"
EOF
chmod +x "$ROOTFS/usr/local/bin/owl"

# 3c. Setup bwrap-shim
echo "--- Setting up bwrap-shim ---"
mkdir -p "$ROOTFS/usr/local/bin"
cp "$ROOT_DIR/app/src/main/assets/bwrap-shim.sh" "$ROOTFS/usr/local/bin/bwrap"
chmod +x "$ROOTFS/usr/local/bin/bwrap"

# 3d. Setup omalauncher directories
echo "--- Setting up omalauncher directories ---"
mkdir -p "$ROOTFS/root/.config/omalauncher/widgets"
mkdir -p "$ROOTFS/root/.config/omalauncher/style"
mkdir -p "$ROOTFS/root/.config/omalauncher/home"
mkdir -p "$ROOTFS/root/.config/omarchy/themes"
mkdir -p "$ROOTFS/root/.config/omarchy/backgrounds"
mkdir -p "$ROOTFS/root/.local/share/omarchy"
mkdir -p "$ROOTFS/root/.local/share/applications"
mkdir -p "$ROOTFS/var/lib/omalauncher-link"

# 3e. Setup droiddeck directories
echo "--- Setting up droiddeck directories ---"
mkdir -p "$ROOTFS/usr/local/bin"
mkdir -p "$ROOTFS/usr/local/lib/droiddeck"
mkdir -p "$ROOTFS/usr/local/share/droiddeck"
mkdir -p "$ROOTFS/usr/local/lib/droiddeck-pipewire"
mkdir -p "$ROOTFS/usr/local/lib/mangoapp"
mkdir -p "$ROOTFS/usr/local/lib/droiddeck-xclipse"
mkdir -p "$ROOTFS/usr/local/lib/droiddeck-vr"
mkdir -p "$ROOTFS/usr/local/lib/droiddeck-gpuload"
mkdir -p "$ROOTFS/usr/local/lib/droiddeck-xbox"
mkdir -p "$ROOTFS/usr/local/lib/droiddeck-comet"
mkdir -p "$ROOTFS/usr/local/lib/droiddeck-ubisoft"
mkdir -p "$ROOTFS/usr/local/lib/droiddeck-rockstar"
mkdir -p "$ROOTFS/usr/local/lib/droiddeck-epic"
mkdir -p "$ROOTFS/usr/local/lib/droiddeck-msitools"
mkdir -p "$ROOTFS/usr/local/lib/droiddeck-uruntime"
mkdir -p "$ROOTFS/root/.local/share/flatpak"
mkdir -p "$ROOTFS/var/lib/flatpak"

# 3f. Setup agentic update system
echo "--- Setting up agentic update system ---"
mkdir -p "$ROOTFS/usr/local/bin"
cat > "$ROOTFS/usr/local/bin/omadeck-update" <<'UPDATESCRIPT'
#!/bin/bash
# omadeck-update: Agentic rootfs update tool
# Agents can call this to check/download/apply rootfs updates

set -euo pipefail

CATALOG_URL="https://raw.githubusercontent.com/omadeck/omadeck-rootfs/main/catalog.json"
ROOTFS_DIR="/root"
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
    # Atomic swap (similar to DroidDeck's LinuxRuntimeInstaller)
    local rootfs="/omadeck-rootfs"
    local staging="/omadeck-rootfs.new"
    local old="/omadeck-rootfs.old"
    echo "Extracting to $staging..."
    rm -rf "$staging"
    mkdir -p "$staging"
    zstd -dc "$archive" | tar -xf - -C "$staging"
    echo "Swapping rootfs..."
    # Carry user data (similar to DroidDeck's carryUserData)
    carry_user_data "$rootfs" "$staging"
    # Atomic rename
    if [[ -d "$rootfs" ]]; then
        mv "$rootfs" "$old"
    fi
    mv "$staging" "$rootfs"
    echo "$version" > "$CURRENT_VERSION_FILE"
    # Cleanup
    rm -rf "$old"
    run_hooks "post-update" "$version"
    echo "Update to $version applied successfully"
}

carry_user_data() {
    local old_root="$1"
    local new_root="$2"
    # Paths to preserve across updates
    local carry_paths=(
        "root/.config/omalauncher"
        "root/.config/omarchy"
        "root/.local/share/omarchy"
        "root/.local/share/flatpak"
        "var/lib/flatpak"
        "var/lib/omalauncher-link"
        "etc/ssh"
        "root/.ssh"
        "root/.gitconfig"
        "root/.bashrc"
        "root/.profile"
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
    echo "Rollback not fully implemented - would need previous version tracking"
    # TODO: Implement rollback using /omadeck-rootfs.old or version history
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

# Create hook directories
mkdir -p "$ROOTFS/usr/local/share/omadeck/hooks/pre-update"
mkdir -p "$ROOTFS/usr/local/share/omadeck/hooks/post-update"

# Example hook: notify agent framework of update
cat > "$ROOTFS/usr/local/share/omadeck/hooks/pre-update/notify-agents" <<'HOOK'
#!/bin/bash
# Notify running agents that an update is about to happen
# Agents should save state and prepare for restart
VERSION="$1"
PHASE="$2"
echo "[$PHASE] Rootfs update to $VERSION starting - notifying agents..."
# Could write to agent inbox, send signal, etc.
# For now just log
logger -t omadeck-update "Pre-update hook: notifying agents of update to $VERSION"
HOOK
chmod +x "$ROOTFS/usr/local/share/omadeck/hooks/pre-update/notify-agents"

cat > "$ROOTFS/usr/local/share/omadeck/hooks/post-update/restart-agents" <<'HOOK'
#!/bin/bash
# Restart agents after update
VERSION="$1"
PHASE="$2"
echo "[$PHASE] Rootfs update to $VERSION complete - restarting agents..."
# Could trigger agent restart via launcher's agent management
logger -t omadeck-update "Post-update hook: restarting agents after update to $VERSION"
HOOK
chmod +x "$ROOTFS/usr/local/share/omadeck/hooks/post-update/restart-agents"

# 3g. Cleanup docs, locales, man pages to reduce size
echo "--- Cleaning up ---"
rm -rf "$ROOTFS/usr/share/man" "$ROOTFS/usr/share/doc" "$ROOTFS/usr/share/info"
# Keep only en_US and en_GB locales
find "$ROOTFS/usr/share/locale" -mindepth 1 -maxdepth 1 -type d ! -name 'en_*' -exec rm -rf {} + 2>/dev/null || true
# Remove firmware (loaded from host)
rm -rf "$ROOTFS/usr/lib/firmware" 2>/dev/null || true
# Remove kernel modules (provided by host)
rm -rf "$ROOTFS/usr/lib/modules" 2>/dev/null || true

# 4. Create version file
echo "$VERSION" > "$ROOTFS/etc/omadeck-rootfs-version"

# 5. Create catalog entry for this build
CATALOG_ENTRY=$(cat <<EOF
{
  "version": "$VERSION",
  "date": "$(date -u +%Y-%m-%d)",
  "base": "$BASE",
  "architecture": "$ARCH",
  "url": "https://github.com/omadeck/omadeck-rootfs/releases/download/v$VERSION/rootfs.tar.zst",
  "sha256": "TO_BE_COMPUTED",
  "size": 0
}
EOF
)
echo "$CATALOG_ENTRY" > "$OUT_DIR/catalog-entry.json"

# 6. Package rootfs
echo "=== Packaging rootfs ==="
ARCHIVE="$OUT_DIR/rootfs-$VERSION.tar.zst"
cd "$ROOTFS"
tar -cf - --sort=name --owner=0 --group=0 --mtime="@0" . | zstd -19 -T0 -c > "$ARCHIVE"

# 7. Compute SHA256 and size
SHA256=$(sha256sum "$ARCHIVE" | cut -d' ' -f1)
SIZE=$(stat -c%s "$ARCHIVE")

echo "=== Build complete ==="
echo "Archive: $ARCHIVE"
echo "SHA256:  $SHA256"
echo "Size:    $SIZE bytes"

# Update catalog entry with actual values
jq --arg sha "$SHA256" --argjson size "$SIZE" '.sha256 = $sha | .size = $size' "$OUT_DIR/catalog-entry.json" > "$OUT_DIR/catalog-entry-final.json"

# Update rootfs-build.json with SHA256
jq --arg sha "$SHA256" '.sha256 = $sha' "$SCRIPT_DIR/rootfs-build.json" > "$OUT_DIR/rootfs-build-final.json"

echo ""
echo "To publish:"
echo "  1. Create GitHub release with tag v$VERSION"
echo "  2. Upload $ARCHIVE"
echo "  3. Update catalog.json with entry from $OUT_DIR/catalog-entry-final.json"
echo ""
echo "Agents can then use: omadeck-update check/download/apply"