#!/bin/bash
# install.sh — one-shot installer for read-write NTFS support on macOS,
# using ntfs-3g (Tuxera, GPLv2) linked against FUSE-T (no kext, no SIP changes).
#
# Usage:
#   ./install.sh
#
# What it does, with as little manual intervention as possible:
#   1. Checks for Xcode Command Line Tools and Homebrew (prerequisites you
#      must already have — we don't silently install Homebrew for you).
#   2. Installs build dependencies and FUSE-T via Homebrew.
#   3. Clones macos-fuse-t/ntfs-3g, applies our macOS install-path patch.
#   4. Builds and installs ntfs-3g linked against FUSE-T into /usr/local.
#   5. Installs the ntfs-mount / ntfs-unmount / ntfs-autowatch helper scripts.
#      Auto-mount on plug-in is NOT enabled — it's a separate, explicit
#      opt-in (ntfs-autowatch --enable), see README.
#
# You will be asked for your password ONCE (sudo keep-alive handles the rest).

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BUILD_DIR="${TMPDIR:-/tmp}/free-ntfs-mac-build"
NTFS3G_REPO="https://github.com/macos-fuse-t/ntfs-3g.git"
PREFIX="${PREFIX:-/usr/local}"
LOG_DIR="$(mktemp -d)"   # private, unlike fixed names in /tmp

say()  { printf '\033[1;34m==>\033[0m %s\n' "$1"; }
warn() { printf '\033[1;33m!!\033[0m %s\n' "$1"; }
die()  { printf '\033[1;31mERROR:\033[0m %s\n' "$1" >&2; exit 1; }

# --- 0. Prerequisites -------------------------------------------------------
command -v xcode-select >/dev/null 2>&1 && xcode-select -p >/dev/null 2>&1 \
  || die "Xcode Command Line Tools are not installed. Run: xcode-select --install"

command -v brew >/dev/null 2>&1 \
  || die "Homebrew not found. Install it from https://brew.sh and run this script again."

say "Prerequisites OK (Xcode CLT, Homebrew)."

# --- 1. Ask for sudo once, keep it alive for the whole script ---------------
say "Your password is needed once, to install FUSE-T and the programs in /usr/local."
sudo -v
( while true; do sudo -n true; sleep 60; kill -0 "$$" 2>/dev/null || exit; done ) 2>/dev/null &
SUDO_KEEPALIVE_PID=$!
trap 'kill "$SUDO_KEEPALIVE_PID" 2>/dev/null || true' EXIT

# --- 2. Build dependencies via Homebrew -------------------------------------
say "Installing build dependencies (autoconf, automake, libtool, pkgconf, m4, gnutls, libgcrypt, git)..."
brew install autoconf automake libtool pkgconf m4 gnutls libgcrypt git >/dev/null

say "Installing FUSE-T (userspace file system, no kernel extension, no SIP change)..."
brew install --cask fuse-t

# --- 3. Fetch and patch ntfs-3g ---------------------------------------------
say "Downloading the ntfs-3g source (macos-fuse-t fork)..."
rm -rf "$BUILD_DIR"
git clone --depth 1 "$NTFS3G_REPO" "$BUILD_DIR"

say "Applying the patch for macOS install paths..."
git -C "$BUILD_DIR" apply "$REPO_DIR/patches/0001-fix-macos-install-hook.patch"

# --- 4. Build -----------------------------------------------------------
say "Generating the configure script (autoreconf)..."
( cd "$BUILD_DIR" && autoreconf --verbose --install --force >"$LOG_DIR/autoreconf.log" 2>&1 ) \
  || die "autoreconf failed, log in $LOG_DIR/autoreconf.log"

say "Configuring the build against FUSE-T..."
( cd "$BUILD_DIR" && ./configure \
    --prefix="$PREFIX" \
    --bindir="$PREFIX/bin" \
    --sbindir="$PREFIX/bin" \
    --with-fuse=external \
    FUSE_CFLAGS="-I/usr/local/include/fuse" \
    FUSE_LIBS="-L/usr/local/lib -Wl,-rpath,/usr/local/lib -lfuse-t" \
    LDFLAGS="-Wl,-headerpad_max_install_names" \
    >"$LOG_DIR/configure.log" 2>&1 ) \
  || die "configure failed, log in $LOG_DIR/configure.log"

say "Building (this can take a few minutes)..."
( cd "$BUILD_DIR" && make -j"$(sysctl -n hw.ncpu)" >"$LOG_DIR/make.log" 2>&1 ) \
  || die "make failed, log in $LOG_DIR/make.log"

say "Installing into $PREFIX/bin (as root, authorised above)..."
( cd "$BUILD_DIR" && sudo make install \
    rootbindir="$PREFIX/bin" \
    rootsbindir="$PREFIX/bin" \
    >"$LOG_DIR/install.log" 2>&1 ) \
  || die "make install failed, log in $LOG_DIR/install.log"

# The build system doesn't reliably propagate -Wl,-rpath from FUSE_LIBS into
# the final link step, so the installed binaries don't know where to find
# their libraries at runtime. Fix it directly on the installed binaries —
# this is the one part of the whole pipeline that needs a manual nudge, and
# install_name_tool is the proven, reliable way to do it.
#
# Two rpaths are needed: $PREFIX/lib for our own libntfs-3g.dylib, and
# /usr/local/lib for FUSE-T's libfuse-t.dylib — FUSE-T always installs there
# via its Homebrew cask regardless of what PREFIX we use for ntfs-3g itself.
say "Fixing the library paths in the installed programs..."
for bin in ntfs-3g lowntfs-3g; do
  sudo install_name_tool -add_rpath "$PREFIX/lib" "$PREFIX/bin/$bin" 2>/dev/null || true
  if [ "$PREFIX/lib" != "/usr/local/lib" ]; then
    sudo install_name_tool -add_rpath "/usr/local/lib" "$PREFIX/bin/$bin" 2>/dev/null || true
  fi
done

# --- 5. Install helper scripts ----------------------------------------------
say "Installing ntfs-mount / ntfs-unmount / ntfs-autowatch into $PREFIX/bin..."
sudo install -m 755 "$REPO_DIR/bin/ntfs-mount"     "$PREFIX/bin/ntfs-mount"
sudo install -m 755 "$REPO_DIR/bin/ntfs-unmount"   "$PREFIX/bin/ntfs-unmount"
sudo install -m 755 "$REPO_DIR/bin/ntfs-autowatch" "$PREFIX/bin/ntfs-autowatch"

# --- 6. Verify ----------------------------------------------------------
say "Final check..."
"$PREFIX/bin/ntfs-3g" --version || die "ntfs-3g is installed but does not run — check the messages above."

echo
say "Done! Plug in an NTFS drive and run:  ntfs-mount"
echo "   (it finds the connected NTFS volumes and asks before making each one writable)"
echo
echo "   Optional — mount automatically whenever you plug in an NTFS drive:"
echo "     ntfs-autowatch --enable      (to turn it off: ntfs-autowatch --disable)"
if launchctl print system/local.free-ntfs-mac.autowatch >/dev/null 2>&1; then
  echo
  echo "   Auto-mount is already on and still runs the previous version. To update it:"
  echo "     ntfs-autowatch --enable"
fi
