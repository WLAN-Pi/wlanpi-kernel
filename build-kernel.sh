#!/bin/bash

# Build script for cross-compiling and packaging Linux kernels for Raspberry Pi
# Supports: Pi 4/CM4 (v8, 4KB pages) and Pi 5 (2712, 16KB pages)
# Target: ARM64
# Authors: Jerry Olla <jerryolla@gmail.com>, Josh Schmelzle <josh@joshschmelzle.com>
#
# Usage: ./build-kernel.sh [TARGET]
#
# TARGET options:
#   v8|rpi4      - Build only Pi 4/CM4 kernel (v8, 4KB pages)
#   2712|rpi5    - Build only Pi 5 kernel (2712, 16KB pages)
#   both|all     - Build both kernels (default)
#
# Environment variables:
#   BUILD_TARGET    - Same as TARGET argument (env overrides CLI arg)
#   DEBIAN_RELEASE  - Suite segment in .deb names (default trixie).
#   CI              - Set to 'true' to indicate CI environment
#
# Examples:
#   ./build-kernel.sh              # Build both kernels for trixie
#   ./build-kernel.sh v8           # Build v8 only for trixie
#   BUILD_TARGET=2712 ./build-kernel.sh  # Build 2712 via env var

set -euo pipefail  # Enable strict error handling

DEBIAN_RELEASE="${DEBIAN_RELEASE:-trixie}"

# Support both CLI args and environment variables (env takes precedence for CI)
BUILD_TARGET="${BUILD_TARGET:-${1:-both}}"

case "$BUILD_TARGET" in
    v8|pi4|rpi4)
        BUILD_PI4=true
        BUILD_PI5=false
        ;;
    2712|pi5|rpi5)
        BUILD_PI4=false
        BUILD_PI5=true
        ;;
    both|all|dual)
        BUILD_PI4=true
        BUILD_PI5=true
        ;;
    *)
        echo "Usage: $0 [v8|2712|both]"
        echo ""
        echo "Arguments:"
        echo "  v8|rpi4    - Build only Pi 4/CM4 kernel (v8, 4KB pages)"
        echo "  2712|rpi5  - Build only Pi 5 kernel (2712, 16KB pages)"
        echo "  both|all   - Build both kernels (default)"
        echo ""
        echo "Environment variables:"
        echo "  BUILD_TARGET    - Override target selection (for CI)"
        echo "  DEBIAN_RELEASE  - Suite segment in .deb names (default trixie)."
        echo ""
        echo "Examples:"
        echo "  DEBIAN_RELEASE=trixie ./build-kernel.sh v8"
        echo ""
        exit 1
        ;;
esac

echo "Building for Debian release: $DEBIAN_RELEASE"

# Enable detailed logging (unbuffered)
LOG_FILE="build_kernel.log"
exec > >(stdbuf -oL tee "$LOG_FILE") 2>&1

# Track build timing
BUILD_START_TIME=$(date +%s)
BUILD_START_TIMESTAMP=$(date '+%Y-%m-%d %H:%M:%S %Z')
echo "========================================"
if [ "$BUILD_PI4" = true ] && [ "$BUILD_PI5" = true ]; then
    echo "Kernel Build Started (Pi 4 + Pi 5)"
elif [ "$BUILD_PI4" = true ]; then
    echo "Kernel Build Started (Pi 4 only)"
else
    echo "Kernel Build Started (Pi 5 only)"
fi
echo "========================================"
echo ""
echo "Started at: ${BUILD_START_TIMESTAMP}"
echo "========================================"
echo ""

# Determine the directory where the script resides
BASE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Kbuild warns on device module builds unless `gcc --version` matches CONFIG_CC_VERSION_TEXT.
CROSS_COMPILE="aarch64-linux-gnu-"
if [ "$(uname -m)" = aarch64 ]; then
    CROSS_COMPILE=""
fi

# Check required tools
echo "Checking for required tools..."
MISSING_TOOLS=()
for tool in git make gcc "${CROSS_COMPILE}gcc" patch dpkg-deb; do
    if ! command -v "$tool" &> /dev/null; then
        MISSING_TOOLS+=("$tool")
    fi
done

if [ ${#MISSING_TOOLS[@]} -gt 0 ]; then
    echo "ERROR: The following required tools are missing:"
    printf '  - %s\n' "${MISSING_TOOLS[@]}"
    echo ""
    echo "Please install the missing tools and try again."
    exit 1
fi
echo "All required tools found."
echo ""

# Configuration Variables
KERNEL_REPO="https://github.com/raspberrypi/linux.git"
KERNEL_BRANCH="rpi-7.4.y"
KERNEL_SRC_DIR="$BASE_DIR/linux"
OUTPUT_PATH="$BASE_DIR/output"
ARCH="arm64"
PATCHES_DIR="$BASE_DIR/patches"
NUM_CORES=$(nproc)

# Pi 4 (bcm2711) Configuration
BCM2711_BASE_CONFIG="bcm2711_defconfig"
BCM2711_CUSTOM_CONFIG="$BASE_DIR/wlanpi_v8_defconfig"
BCM2711_KERNEL_IMAGE="wlanpi-kernel8.img"

# Pi 5 (bcm2712) Configuration
BCM2712_BASE_CONFIG="bcm2712_defconfig"
BCM2712_CUSTOM_CONFIG="$BASE_DIR/wlanpi_2712_defconfig"
BCM2712_KERNEL_IMAGE="wlanpi-kernel_2712.img"

# Output directories
DTB_OUTPUT_DIR="$OUTPUT_PATH/boot/firmware/"
DTBO_OUTPUT_DIR="$OUTPUT_PATH/boot/firmware/overlays/"
MODULES_OUTPUT_DIR="$OUTPUT_PATH/lib/modules"
HEADERS_OUTPUT_DIR="$OUTPUT_PATH/linux-headers"

# Debian Package Metadata (using DEBIAN_RELEASE)
PACKAGE_NAME_V8="wlanpi-kernel-${DEBIAN_RELEASE}-v8"
PACKAGE_NAME_2712="wlanpi-kernel-${DEBIAN_RELEASE}-2712"
PACKAGE_NAME_DUAL="wlanpi-kernel-${DEBIAN_RELEASE}"
HEADERS_PACKAGE_NAME="wlanpi-kernel-headers-${DEBIAN_RELEASE}"

# Trap for error handling and timing
TERM_CALLED=false

term() {
	# Prevent double-execution when both ERR and EXIT traps fire
	if [ "$TERM_CALLED" = true ]; then
		return
	fi
	TERM_CALLED=true

	EXIT_CODE=$?
	if [ "$EXIT_CODE" -ne 0 ]; then
		BUILD_FAIL_TIME=$(date +%s)
		BUILD_FAIL_TIMESTAMP=$(date '+%Y-%m-%d %H:%M:%S %Z')
		if [ -n "${BUILD_START_TIME}" ]; then
			BUILD_FAIL_DURATION=$((BUILD_FAIL_TIME - BUILD_START_TIME))
			BUILD_FAIL_FORMATTED=$(printf '%02d:%02d:%02d' $((BUILD_FAIL_DURATION/3600)) $((BUILD_FAIL_DURATION%3600/60)) $((BUILD_FAIL_DURATION%60)))
			echo ""
			echo "========================================"
			echo "Build FAILED (exit code: $EXIT_CODE)"
			echo "========================================"
			echo "Started:  ${BUILD_START_TIMESTAMP}"
			echo "Failed:   ${BUILD_FAIL_TIMESTAMP}"
			echo "Duration: ${BUILD_FAIL_FORMATTED}"
			echo "========================================"
			echo ""
		else
			echo "Build failed (exit code: $EXIT_CODE)"
		fi
	fi
}

trap 'term; echo "Error encountered at line $LINENO. Exiting."; exit 1' ERR
trap 'term' EXIT INT TERM

# Initialize output directories
echo "Creating output directories..."
mkdir -p "$(dirname "$DTB_OUTPUT_DIR")" \
         "$DTB_OUTPUT_DIR" \
         "$DTBO_OUTPUT_DIR" \
         "$MODULES_OUTPUT_DIR" \
         "$HEADERS_OUTPUT_DIR"

# Clone or update the kernel source repository
if [ ! -d "$KERNEL_SRC_DIR" ]; then
    echo "Cloning kernel source from $KERNEL_REPO..."
    git clone --depth=1 -b "$KERNEL_BRANCH" "$KERNEL_REPO" "$KERNEL_SRC_DIR"
else
    echo "Kernel source directory exists. Updating..."
    cd "$KERNEL_SRC_DIR"

    # Fetch the branch
    git fetch --depth=1 origin "$KERNEL_BRANCH":"$KERNEL_BRANCH" 2>/dev/null || \
    git fetch --depth=1 origin "$KERNEL_BRANCH"

    # Clean working directory before checkout
    git reset --hard HEAD 2>/dev/null || true
    git clean -fdx 2>/dev/null || true

    # Force checkout the branch (-B creates or resets branch)
    git checkout -B "$KERNEL_BRANCH" FETCH_HEAD
    cd "$BASE_DIR"
fi

# Record the exact sources this build uses (shipped in each package's copyright file)
KERNEL_COMMIT=$(git -C "$KERNEL_SRC_DIR" rev-parse HEAD)
BUILD_COMMIT=$(git -C "$BASE_DIR" rev-parse HEAD 2>/dev/null || echo "unknown")
echo "Kernel source: $KERNEL_REPO ($KERNEL_BRANCH) at $KERNEL_COMMIT"
echo "Build repo: https://github.com/WLAN-Pi/wlanpi-kernel at $BUILD_COMMIT"

# Apply patches once, on the shared source tree, before building any variant.
# Both bcm2711 and bcm2712 build from this same tree, so patching here (rather
# than inside a variant build) ensures v8, 2712, and both targets are patched.
echo "Checking for patches in $PATCHES_DIR..."
shopt -s nullglob
patches=("$PATCHES_DIR"/*.patch)
if [ ${#patches[@]} -gt 0 ]; then
    echo "Applying ${#patches[@]} patch(es)..."
    patch_failures=0
    cd "$KERNEL_SRC_DIR"
    for patch in "${patches[@]}"; do
        echo "Applying patch: $(basename "$patch")"
        if ! patch -p1 --ignore-whitespace -N < "$patch"; then
            echo "ERROR: failed to apply $(basename "$patch")"
            patch_failures=$((patch_failures + 1))
        fi
    done
    cd "$BASE_DIR"
    if [ "$patch_failures" -ne 0 ]; then
        echo "ERROR: $patch_failures patch(es) failed to apply"
        exit 1
    fi
else
    echo "No patches found in $PATCHES_DIR."
fi
shopt -u nullglob

# Export environment variables
export ARCH="$ARCH"
export CROSS_COMPILE="$CROSS_COMPILE"

# Function to build a kernel variant
build_kernel_variant() {
    local VARIANT="$1"
    local BASE_CONFIG="$2"
    local CUSTOM_CONFIG="$3"
    local KERNEL_IMAGE_NAME="$4"

    echo ""
    echo "========================================"
    echo "Building Kernel: $VARIANT"
    echo "========================================"
    echo "Base config: $BASE_CONFIG"
    echo "Custom config: $(basename "$CUSTOM_CONFIG")"
    echo "Output kernel: $KERNEL_IMAGE_NAME"
    echo "========================================"
    echo ""

    cd "$KERNEL_SRC_DIR"

    # Clean previous build artifacts
    echo "Cleaning previous build artifacts..."
    make mrproper

    # Configure the kernel
    echo "Loading base config: $BASE_CONFIG..."
    make "$BASE_CONFIG"

    echo "Merging custom config: $(basename "$CUSTOM_CONFIG")..."
    if [ -f "$CUSTOM_CONFIG" ]; then
        ./scripts/kconfig/merge_config.sh "arch/$ARCH/configs/$BASE_CONFIG" "$CUSTOM_CONFIG"
        make olddefconfig
    else
        echo "ERROR: Custom config file $CUSTOM_CONFIG not found."
        exit 1
    fi

    # Build the kernel
    echo "Building kernel Image..."
    make -j"$NUM_CORES" Image

    echo "Building modules..."
    make -j"$NUM_CORES" modules

    # Get kernel version BEFORE installing modules
    KERNEL_VERSION=$(make kernelrelease)
    echo "Kernel version: $KERNEL_VERSION"

    echo "Installing modules to $MODULES_OUTPUT_DIR/$KERNEL_VERSION..."
    make INSTALL_MOD_PATH="$OUTPUT_PATH" modules_install
    # modules_install links build/source to this tree (a CI runner path).
    # The headers package owns build; the kernel package must not ship them.
    rm -f "$MODULES_OUTPUT_DIR/$KERNEL_VERSION/build" "$MODULES_OUTPUT_DIR/$KERNEL_VERSION/source"

    echo "Building Device Tree Blobs (DTBs)..."
    make -j"$NUM_CORES" dtbs

    # Collect kernel image
    echo "Collecting kernel image..."
    if [ ! -f "arch/arm64/boot/Image" ]; then
        echo "ERROR: Kernel image not found!"
        exit 1
    fi

    local IMAGE_OUTPUT="$OUTPUT_PATH/boot/firmware/$KERNEL_IMAGE_NAME"
    mkdir -p "$(dirname "$IMAGE_OUTPUT")"
    cp arch/arm64/boot/Image "$IMAGE_OUTPUT"

    if [ "$DTBS_COLLECTED" = false ]; then
        echo "Collecting DTBs and overlays..."
        find arch/arm64/boot/dts/ -name '*.dtb' -not -path '*/overlays/*' -exec cp {} "$DTB_OUTPUT_DIR" \;
        find arch/arm64/boot/dts/overlays/ \( -name '*.dtbo' -o -name '*.dtb' \) -exec cp {} "$DTBO_OUTPUT_DIR" \;
        DTBS_COLLECTED=true
    fi

    # Prepare kernel headers: the tree an out-of-tree module build needs
    # (Makefile, arch/arm64, include/generated, Module.symvers, scripts),
    # collected by the kernel's own helper as `make bindeb-pkg` does.
    # No headers_install: those uapi headers belong to linux-libc-dev.
    echo "Preparing kernel headers for $KERNEL_VERSION..."
    local VARIANT_HEADERS_DIR="$HEADERS_OUTPUT_DIR/$KERNEL_VERSION"
    local HEADERS_SRC_DIR="$VARIANT_HEADERS_DIR/usr/src/linux-headers-$KERNEL_VERSION"
    rm -rf "$VARIANT_HEADERS_DIR"
    mkdir -p "$VARIANT_HEADERS_DIR/lib/modules/$KERNEL_VERSION"
    # fixdep/modpost run on the Pi. Rebuild them with the target compiler
    # only when cross-compiling from a non-arm64 host (needs arm64 libc,
    # e.g. crossbuild-essential-arm64); on arm64 the host build already fits.
    local EXTMOD_CC='$(CC)'
    if [ "$(uname -m)" = aarch64 ]; then
        EXTMOD_CC='$(HOSTCC)'
    fi
    make run-command \
        KBUILD_RUN_COMMAND="CC=$EXTMOD_CC \$(srctree)/scripts/package/install-extmod-build $HEADERS_SRC_DIR"
    cp .config "$HEADERS_SRC_DIR/"

    # Create build symlink
    ln -sf "/usr/src/linux-headers-$KERNEL_VERSION" \
        "$VARIANT_HEADERS_DIR/lib/modules/$KERNEL_VERSION/build"

    echo ""
    echo "✓ $VARIANT kernel build complete"
    echo ""

    # Return kernel version via global variable (avoid capturing all echo output)
    BUILT_KERNEL_VERSION="$KERNEL_VERSION"
}

# Build kernel variants based on target selection
# Initialize version variables
BCM2711_VERSION=""
BCM2712_VERSION=""
DTBS_COLLECTED=false

if [ "$BUILD_PI4" = true ]; then
    build_kernel_variant "bcm2711" "$BCM2711_BASE_CONFIG" "$BCM2711_CUSTOM_CONFIG" "$BCM2711_KERNEL_IMAGE"
    BCM2711_VERSION="$BUILT_KERNEL_VERSION"
fi

if [ "$BUILD_PI5" = true ]; then
    build_kernel_variant "bcm2712" "$BCM2712_BASE_CONFIG" "$BCM2712_CUSTOM_CONFIG" "$BCM2712_KERNEL_IMAGE"
    BCM2712_VERSION="$BUILT_KERNEL_VERSION"
fi

echo ""
echo "========================================"
echo "Kernel Builds Complete"
echo "========================================"
if [ "$BUILD_PI4" = true ]; then
    echo "Pi 4 kernel version:  $BCM2711_VERSION"
fi
if [ "$BUILD_PI5" = true ]; then
    echo "Pi 5 kernel version:  $BCM2712_VERSION"
fi
echo "========================================"
echo ""

# Write usr/share/doc/<package>/copyright, COPYING and GPL-2.0 into a package
# tree: the source location and license for a kernel or headers package.
write_package_docs() {
    local PKG_DIR="$1"
    local PKG_NAME="$2"
    local INCLUDE_PI4="$3"      # yes/no
    local INCLUDE_PI5="$4"      # yes/no
    local DOC_DIR="$PKG_DIR/usr/share/doc/$PKG_NAME"
    mkdir -p "$DOC_DIR"
    local DEFCONFIGS=""
    if [ "$INCLUDE_PI4" == "yes" ]; then
        DEFCONFIGS="$BCM2711_BASE_CONFIG + $(basename "$BCM2711_CUSTOM_CONFIG")"
    fi
    if [ "$INCLUDE_PI5" == "yes" ]; then
        DEFCONFIGS="${DEFCONFIGS:+$DEFCONFIGS, }$BCM2712_BASE_CONFIG + $(basename "$BCM2712_CUSTOM_CONFIG")"
    fi
    cp "$KERNEL_SRC_DIR/COPYING" "$DOC_DIR/COPYING"
    cp "$KERNEL_SRC_DIR/LICENSES/preferred/GPL-2.0" "$DOC_DIR/GPL-2.0"
    cat <<EOF > "$DOC_DIR/copyright"
Format: https://www.debian.org/doc/packaging-manuals/copyright-format/1.0/
Upstream-Name: linux
Source: https://github.com/raspberrypi/linux
Comment: Built from $KERNEL_REPO branch $KERNEL_BRANCH
 at commit $KERNEL_COMMIT, with the patches/ directory and config
 $DEFCONFIGS
 from https://github.com/WLAN-Pi/wlanpi-kernel at commit $BUILD_COMMIT.

Files: *
Copyright: Linus Torvalds and others
License: GPL-2.0
 See /usr/share/doc/$PKG_NAME/COPYING and
 /usr/share/doc/$PKG_NAME/GPL-2.0.
EOF
}

# Function to build a kernel package
build_kernel_package() {
    local PKG_NAME="$1"
    local PKG_DESC="$2"
    local INCLUDE_PI4="$3"      # yes/no
    local INCLUDE_PI5="$4"      # yes/no
    local PKG_VERSION="$5"      # variant-specific version
    local PKG_DIR="$BASE_DIR/package-${PKG_NAME}"

    echo ""
    echo "========================================"
    echo "Building package: $PKG_NAME"
    echo "========================================"

    rm -rf "$PKG_DIR"
    mkdir -p "$PKG_DIR/DEBIAN" \
             "$PKG_DIR/usr/local/lib/wlanpi-kernel/boot/firmware/overlays" \
             "$PKG_DIR/lib/modules"

    write_package_docs "$PKG_DIR" "$PKG_NAME" "$INCLUDE_PI4" "$INCLUDE_PI5"

    # Copy kernel images based on what's included
    if [ "$INCLUDE_PI4" == "yes" ]; then
        echo "Including Pi 4 kernel: $BCM2711_KERNEL_IMAGE"
        cp "$OUTPUT_PATH/boot/firmware/$BCM2711_KERNEL_IMAGE" \
           "$PKG_DIR/usr/local/lib/wlanpi-kernel/boot/firmware/"
    fi

    if [ "$INCLUDE_PI5" == "yes" ]; then
        echo "Including Pi 5 kernel: $BCM2712_KERNEL_IMAGE"
        cp "$OUTPUT_PATH/boot/firmware/$BCM2712_KERNEL_IMAGE" \
           "$PKG_DIR/usr/local/lib/wlanpi-kernel/boot/firmware/"
    fi

    # Copy DTBs and overlays (shared by all packages)
    echo "Copying DTBs and overlays..."
    if compgen -G "$DTB_OUTPUT_DIR"*.dtb > /dev/null; then
        cp "$DTB_OUTPUT_DIR"*.dtb "$PKG_DIR/usr/local/lib/wlanpi-kernel/boot/firmware/"
    fi
    if compgen -G "$DTBO_OUTPUT_DIR"*.dtbo > /dev/null; then
        cp "$DTBO_OUTPUT_DIR"*.dtbo "$PKG_DIR/usr/local/lib/wlanpi-kernel/boot/firmware/overlays/"
    fi
    if compgen -G "$DTBO_OUTPUT_DIR"*.dtb > /dev/null; then
        cp "$DTBO_OUTPUT_DIR"*.dtb "$PKG_DIR/usr/local/lib/wlanpi-kernel/boot/firmware/overlays/"
    fi

    if [ "$INCLUDE_PI4" == "yes" ]; then
        echo "Including Pi 4 modules: $BCM2711_VERSION"
        cp -r "$MODULES_OUTPUT_DIR/$BCM2711_VERSION" "$PKG_DIR/lib/modules/"
    fi

    if [ "$INCLUDE_PI5" == "yes" ]; then
        echo "Including Pi 5 modules: $BCM2712_VERSION"
        cp -r "$MODULES_OUTPUT_DIR/$BCM2712_VERSION" "$PKG_DIR/lib/modules/"
    fi

    # Determine conflicts
    local CONFLICTS=""
    if [ "$PKG_NAME" == "$PACKAGE_NAME_V8" ]; then
        CONFLICTS="Conflicts: wlanpi-kernel, $PACKAGE_NAME_2712"
    elif [ "$PKG_NAME" == "$PACKAGE_NAME_2712" ]; then
        CONFLICTS="Conflicts: wlanpi-kernel, $PACKAGE_NAME_V8"
    else
        # Dual package conflicts with variant-specific packages
        CONFLICTS="Conflicts: wlanpi-kernel, $PACKAGE_NAME_V8, $PACKAGE_NAME_2712"
    fi

    # Create control file
    cat <<EOF > "$PKG_DIR/DEBIAN/control"
Package: $PKG_NAME
Version: $PKG_VERSION
Section: kernel
Priority: optional
Architecture: arm64
Maintainer: Jerry Olla <jerryolla@gmail.com>
$CONFLICTS
Replaces: wlanpi-kernel
Provides: wlanpi-kernel
Depends: libc6 (>= 2.29)
Description: $PKG_DESC
EOF

    if [ "$INCLUDE_PI4" == "yes" ] && [ "$INCLUDE_PI5" == "no" ]; then
        cat <<EOF >> "$PKG_DIR/DEBIAN/control"
 This package contains a custom Linux kernel for Raspberry Pi 4/CM4 only.
 .
 Optimized for space-constrained deployments (e.g., 8GB eMMC).
 Kernel version: $BCM2711_VERSION
 Kernel image: $BCM2711_KERNEL_IMAGE
EOF
    elif [ "$INCLUDE_PI4" == "no" ] && [ "$INCLUDE_PI5" == "yes" ]; then
        cat <<EOF >> "$PKG_DIR/DEBIAN/control"
 This package contains a custom Linux kernel for Raspberry Pi 5 only.
 .
 Kernel version: $BCM2712_VERSION
 Kernel image: $BCM2712_KERNEL_IMAGE
EOF
    else
        cat <<EOF >> "$PKG_DIR/DEBIAN/control"
 This package contains custom Linux kernels for both Raspberry Pi 4 and Pi 5.
 The firmware automatically selects the appropriate kernel at boot.
 .
 Pi 4/CM4: $BCM2711_VERSION ($BCM2711_KERNEL_IMAGE)
 Pi 5:     $BCM2712_VERSION ($BCM2712_KERNEL_IMAGE)
EOF
    fi

    # Create postinst script
    cat > "$PKG_DIR/DEBIAN/postinst" <<'POSTINST_EOF'
#!/bin/bash
set -e

PACKAGE_KERNEL_DIR="/usr/local/lib/wlanpi-kernel/boot/firmware"

if [ ! -d "$PACKAGE_KERNEL_DIR" ]; then
    echo "ERROR: Package directory $PACKAGE_KERNEL_DIR not found"
    exit 1
fi

# Detect boot partition location
# Priority: existing kernel location, then /boot/firmware, then /boot
if [ -f "/boot/firmware/wlanpi-kernel8.img" ] || [ -f "/boot/firmware/wlanpi-kernel_2712.img" ]; then
    FIRMWARE_DIR="/boot/firmware"
elif [ -f "/boot/wlanpi-kernel8.img" ] || [ -f "/boot/wlanpi-kernel_2712.img" ]; then
    FIRMWARE_DIR="/boot"
elif [ -d "/boot/firmware" ]; then
    FIRMWARE_DIR="/boot/firmware"
elif [ -d "/boot" ]; then
    FIRMWARE_DIR="/boot"
else
    echo "ERROR: Boot partition not found"
    exit 1
fi

CONFIG_TXT="$FIRMWARE_DIR/config.txt"

echo "Installing WLAN Pi kernel to $FIRMWARE_DIR..."

if [ ! -f "$CONFIG_TXT" ]; then
    echo "ERROR: $CONFIG_TXT not found"
    exit 1
fi

if [ ! -f "$CONFIG_TXT.wlanpi-kernel.bak" ]; then
    cp -f "$CONFIG_TXT" "$CONFIG_TXT.wlanpi-kernel.bak"
fi
mkdir -p "$FIRMWARE_DIR/overlays"

# Install kernel images
shopt -s nullglob
kernel_images=("$PACKAGE_KERNEL_DIR"/*.img)
if [ ${#kernel_images[@]} -eq 0 ]; then
    echo "ERROR: No kernel images found in package"
    exit 1
fi

for img in "${kernel_images[@]}"; do
    echo "Installing $(basename "$img")..."
    cp -f "$img" "$FIRMWARE_DIR/"
done

# Install DTBs
dtb_files=("$PACKAGE_KERNEL_DIR"/*.dtb)
if [ ${#dtb_files[@]} -gt 0 ]; then
    echo "Installing ${#dtb_files[@]} DTB files..."
    cp -f "$PACKAGE_KERNEL_DIR/"*.dtb "$FIRMWARE_DIR/"
fi

overlay_files=("$PACKAGE_KERNEL_DIR/overlays/"*.dtbo "$PACKAGE_KERNEL_DIR/overlays/"*.dtb)
if [ ${#overlay_files[@]} -gt 0 ]; then
    echo "Installing ${#overlay_files[@]} overlay files..."
    cp -f "${overlay_files[@]}" "$FIRMWARE_DIR/overlays/"
fi
shopt -u nullglob

# Select kernel for config.txt
HAVE_V8=no
HAVE_PI5=no
if [ -f "$FIRMWARE_DIR/wlanpi-kernel8.img" ]; then
    HAVE_V8=yes
fi
if [ -f "$FIRMWARE_DIR/wlanpi-kernel_2712.img" ]; then
    HAVE_PI5=yes
fi

if [ "$HAVE_V8" = no ] && [ "$HAVE_PI5" = no ]; then
    echo "ERROR: No kernel image found after installation"
    exit 1
fi

# Drop any selection this package previously wrote, plus the legacy global
# kernel= line older versions used, so reinstalls/upgrades stay idempotent.
if grep -q '^# BEGIN WLAN Pi kernel selection$' "$CONFIG_TXT"; then
    sed -i '/^# BEGIN WLAN Pi kernel selection$/,/^# END WLAN Pi kernel selection$/d' "$CONFIG_TXT"
fi
sed -i '/^kernel=wlanpi-kernel8\.img$/d; /^kernel=wlanpi-kernel_2712\.img$/d' "$CONFIG_TXT"

if [ "$HAVE_V8" = yes ] && [ "$HAVE_PI5" = yes ]; then
    # Dual package: the firmware model filters select the matching kernel.
    echo "Configuring boot: Pi 4/CM4 -> wlanpi-kernel8.img, Pi 5/CM5 -> wlanpi-kernel_2712.img..."
    cat >> "$CONFIG_TXT" <<'EOF'
# BEGIN WLAN Pi kernel selection
[pi4]
kernel=wlanpi-kernel8.img
[pi5]
kernel=wlanpi-kernel_2712.img
[all]
# END WLAN Pi kernel selection
EOF
elif [ "$HAVE_PI5" = yes ]; then
    echo "Configuring boot to use wlanpi-kernel_2712.img..."
    echo "kernel=wlanpi-kernel_2712.img" >> "$CONFIG_TXT"
else
    echo "Configuring boot to use wlanpi-kernel8.img..."
    echo "kernel=wlanpi-kernel8.img" >> "$CONFIG_TXT"
fi

sync -f "$FIRMWARE_DIR"

echo "Installation complete"
exit 0
POSTINST_EOF

    chmod 755 "$PKG_DIR/DEBIAN/postinst"

    # Build the package
    dpkg-deb --build "$PKG_DIR" "$OUTPUT_PATH/${PKG_NAME}_${PKG_VERSION}_arm64.deb"

    rm -rf "$PKG_DIR"

    echo "✓ Package built: ${PKG_NAME}_${PKG_VERSION}_arm64.deb"
}

# Prepare Debian packages (three variants: Pi 4 only, Pi 5 only, and dual)
echo ""
echo "========================================"
echo "Building Conditional Kernel Packages"
echo "========================================"

# UTC date + hour so same-day rebuilds get a new, higher version (packagecloud
# rejects duplicates). 10 digits also sorts above the old 8-digit YYYYMMDD.
# ponytail: one build per hour max; add %M if that stops holding.
BUILD_DATE=$(date -u +%Y%m%d%H)

# Create variant-specific package versions
PACKAGE_VERSION_V8="${BCM2711_VERSION}-${BUILD_DATE}"
PACKAGE_VERSION_2712="${BCM2712_VERSION}-${BUILD_DATE}"
# For dual package, use v8 version as base (following RPi convention)
PACKAGE_VERSION_DUAL="${BCM2711_VERSION}-${BUILD_DATE}"

echo "Building packages for selected target(s)..."
echo ""

# Build packages based on what was compiled
if [ "$BUILD_PI4" = true ] && [ "$BUILD_PI5" = false ]; then
    # Pi 4 only build
    echo "Creating v8 package: $PACKAGE_NAME_V8"
    build_kernel_package \
        "$PACKAGE_NAME_V8" \
        "WLAN Pi kernel for Raspberry Pi 4/CM4 (v8, 4KB pages)" \
        "yes" \
        "no" \
        "$PACKAGE_VERSION_V8"

elif [ "$BUILD_PI5" = true ] && [ "$BUILD_PI4" = false ]; then
    # Pi 5 only build
    echo "Creating 2712 package: $PACKAGE_NAME_2712"
    build_kernel_package \
        "$PACKAGE_NAME_2712" \
        "WLAN Pi kernel for Raspberry Pi 5 (2712, 16KB pages)" \
        "no" \
        "yes" \
        "$PACKAGE_VERSION_2712"

else
    echo "Creating all three package variants..."

    # Build v8 package
    build_kernel_package \
        "$PACKAGE_NAME_V8" \
        "WLAN Pi kernel for Raspberry Pi 4/CM4 (v8, 4KB pages)" \
        "yes" \
        "no" \
        "$PACKAGE_VERSION_V8"

    # Build 2712 package
    build_kernel_package \
        "$PACKAGE_NAME_2712" \
        "WLAN Pi kernel for Raspberry Pi 5 (2712, 16KB pages)" \
        "no" \
        "yes" \
        "$PACKAGE_VERSION_2712"

    # Build dual kernel package
    build_kernel_package \
        "$PACKAGE_NAME_DUAL" \
        "WLAN Pi kernel for Raspberry Pi 4/5 (unified)" \
        "yes" \
        "yes" \
        "$PACKAGE_VERSION_DUAL"
fi

# Build headers packages
echo ""
echo "========================================"
echo "Building Kernel Headers Packages"
echo "========================================"

# Prepare headers packages (only for kernels that were built)
HEADER_VERSIONS=()
[ "$BUILD_PI4" = true ] && HEADER_VERSIONS+=("$BCM2711_VERSION")
[ "$BUILD_PI5" = true ] && HEADER_VERSIONS+=("$BCM2712_VERSION")

for KVER in "${HEADER_VERSIONS[@]}"; do
    HEADERS_PKG_DIR="$BASE_DIR/wlanpi-kernel-headers-package-$KVER"
    rm -rf "$HEADERS_PKG_DIR"
    mkdir -p "$HEADERS_PKG_DIR/DEBIAN"

    # Copy headers from output directory
    cp -r "$HEADERS_OUTPUT_DIR/$KVER"/* "$HEADERS_PKG_DIR/"

    # Determine variant name and corresponding kernel package
    # Headers only work with the exact kernel they were built with: that
    # variant's package or the dual package from the same build. Replaces:
    # older kernel packages shipped /lib/modules/<release>/build themselves.
    if [[ "$KVER" == *"v8-wlanpi"* ]]; then
        VARIANT_NAME="v8"
        VARIANT_PKG_VERSION="$PACKAGE_VERSION_V8"
        KERNEL_DEP="$PACKAGE_NAME_V8 (= $PACKAGE_VERSION_V8) | $PACKAGE_NAME_DUAL (= $PACKAGE_VERSION_DUAL)"
        KERNEL_REPLACES="$PACKAGE_NAME_V8, $PACKAGE_NAME_DUAL"
    else
        VARIANT_NAME="2712"
        VARIANT_PKG_VERSION="$PACKAGE_VERSION_2712"
        KERNEL_DEP="$PACKAGE_NAME_2712 (= $PACKAGE_VERSION_2712)"
        KERNEL_REPLACES="$PACKAGE_NAME_2712, $PACKAGE_NAME_DUAL"
        if [ "$BUILD_PI4" = true ]; then
            KERNEL_DEP="$KERNEL_DEP | $PACKAGE_NAME_DUAL (= $PACKAGE_VERSION_DUAL)"
        fi
    fi

    if [ "$VARIANT_NAME" = "v8" ]; then
        write_package_docs "$HEADERS_PKG_DIR" "$HEADERS_PACKAGE_NAME-$VARIANT_NAME" "yes" "no"
    else
        write_package_docs "$HEADERS_PKG_DIR" "$HEADERS_PACKAGE_NAME-$VARIANT_NAME" "no" "yes"
    fi

    # Create control file
    cat <<EOF > "$HEADERS_PKG_DIR/DEBIAN/control"
Package: $HEADERS_PACKAGE_NAME-$VARIANT_NAME
Version: $VARIANT_PKG_VERSION
Section: kernel
Priority: optional
Architecture: arm64
Maintainer: Josh Schmelzle <josh@joshschmelzle.com>
Depends: gcc, make, perl, $KERNEL_DEP
Replaces: $KERNEL_REPLACES
Description: Linux kernel headers for WLAN Pi Raspberry Pi $VARIANT_NAME kernel
 Kernel header files and scripts for WLAN Pi custom kernel development ($VARIANT_NAME variant).
 Version: $KVER
EOF

    # Create postinst
    cat <<EOF > "$HEADERS_PKG_DIR/DEBIAN/postinst"
#!/bin/bash
set -e

KERNEL_VERSION="$KVER"

if [ -d "/usr/src/linux-headers-\$KERNEL_VERSION" ]; then
    rm -f "/lib/modules/\$KERNEL_VERSION/build"
    ln -sf "/usr/src/linux-headers-\$KERNEL_VERSION" "/lib/modules/\$KERNEL_VERSION/build"
    echo "Kernel headers symlink created for \$KERNEL_VERSION"
else
    echo "Warning: Kernel headers directory not found for \$KERNEL_VERSION"
fi

exit 0
EOF

    chmod 755 "$HEADERS_PKG_DIR/DEBIAN/postinst"

    # Build headers package
    echo "Building kernel headers package for $VARIANT_NAME ($KVER)..."
    dpkg-deb --build "$HEADERS_PKG_DIR" \
        "$OUTPUT_PATH/${HEADERS_PACKAGE_NAME}-${VARIANT_NAME}_${VARIANT_PKG_VERSION}_arm64.deb"

    rm -rf "$HEADERS_PKG_DIR"
done

echo ""
echo "========================================"
echo "Packages Created Successfully"
echo "========================================"
echo "Kernel packages:"
if [ "$BUILD_PI4" = true ] && [ "$BUILD_PI5" = false ]; then
    echo "  - ${PACKAGE_NAME_V8}_${PACKAGE_VERSION_V8}_arm64.deb (~30MB)"
elif [ "$BUILD_PI5" = true ] && [ "$BUILD_PI4" = false ]; then
    echo "  - ${PACKAGE_NAME_2712}_${PACKAGE_VERSION_2712}_arm64.deb (~30MB)"
else
    echo "  - ${PACKAGE_NAME_V8}_${PACKAGE_VERSION_V8}_arm64.deb (~30MB)"
    echo "  - ${PACKAGE_NAME_2712}_${PACKAGE_VERSION_2712}_arm64.deb (~30MB)"
    echo "  - ${PACKAGE_NAME_DUAL}_${PACKAGE_VERSION_DUAL}_arm64.deb (~58MB)"
fi
echo ""
echo "Headers packages:"
[ "$BUILD_PI4" = true ] && echo "  - ${HEADERS_PACKAGE_NAME}-v8_${PACKAGE_VERSION_V8}_arm64.deb (~9MB)"
[ "$BUILD_PI5" = true ] && echo "  - ${HEADERS_PACKAGE_NAME}-2712_${PACKAGE_VERSION_2712}_arm64.deb (~9MB)"
echo "========================================"
echo ""

BUILD_END_TIME=$(date +%s)
BUILD_END_TIMESTAMP=$(date '+%Y-%m-%d %H:%M:%S %Z')
BUILD_DURATION=$((BUILD_END_TIME - BUILD_START_TIME))
BUILD_DURATION_FORMATTED=$(printf '%02d:%02d:%02d' $((BUILD_DURATION/3600)) $((BUILD_DURATION%3600/60)) $((BUILD_DURATION%60)))

echo ""
echo "========================================"
echo "Build Summary"
echo "========================================"
echo "Started:  ${BUILD_START_TIMESTAMP}"
echo "Finished: ${BUILD_END_TIMESTAMP}"
echo "Duration: ${BUILD_DURATION_FORMATTED}"
echo "========================================"
echo "Kernels built:"
[ "$BUILD_PI4" = true ] && echo "  Pi 4:  $BCM2711_VERSION -> $BCM2711_KERNEL_IMAGE"
[ "$BUILD_PI5" = true ] && echo "  Pi 5:  $BCM2712_VERSION -> $BCM2712_KERNEL_IMAGE"
echo "========================================"
if [ "$BUILD_PI4" = true ] && [ "$BUILD_PI5" = false ]; then
    echo "Total: 1 kernel package + 1 headers package"
elif [ "$BUILD_PI5" = true ] && [ "$BUILD_PI4" = false ]; then
    echo "Total: 1 kernel package + 1 headers package"
else
    echo "Total: 3 kernel packages + 2 headers packages"
fi
echo "========================================"
echo ""
echo "✓ Build completed successfully."
echo ""
