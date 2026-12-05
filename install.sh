#!/bin/sh
# curl -fsSL https://raw.githubusercontent.com/tuna4ll/votty/main/install.sh | sh
set -eu

asset=votty-linux-amd64.tar.gz
url=https://github.com/tuna4ll/votty/releases/latest/download/$asset
dir=${VOTTY_INSTALL_DIR:-$HOME/.local/bin}

if [ "$(uname -s)-$(uname -m)" != Linux-x86_64 ]; then
	echo "votty: releases are built for Linux x86_64 only; build from source instead" >&2
	exit 1
fi

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
curl -fsSL "$url" -o "$tmp/$asset"
curl -fsSL "$url.sha256" -o "$tmp/$asset.sha256"
(cd "$tmp" && sha256sum -c --quiet "$asset.sha256")
tar xzf "$tmp/$asset" -C "$tmp"
mkdir -p "$dir"
install -m 755 "$tmp/votty/votty" "$dir/votty"
echo "votty installed to $dir/votty"

if ldd "$dir/votty" | grep -q 'not found'; then
	echo "votty needs glfw, fontconfig and harfbuzz:" >&2
	echo "  Arch:          sudo pacman -S glfw fontconfig harfbuzz" >&2
	echo "  Debian/Ubuntu: sudo apt install libglfw3 libfontconfig1 libharfbuzz0b" >&2
	echo "  Fedora:        sudo dnf install glfw fontconfig harfbuzz" >&2
fi
case ":$PATH:" in
*":$dir:"*) ;;
*) echo "add $dir to your PATH to run votty" ;;
esac
