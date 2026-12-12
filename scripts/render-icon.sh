#!/bin/sh
# Render the full-bleed iOS artwork and/or the masked Mac icon.
# Usage: scripts/render-icon.sh [ios|mac|all]
set -eu
cd "$(dirname "$0")/.."

render_svg() {
    if [ -n "${ICON_PYTHON:-}" ]; then
        set -- "$ICON_PYTHON" -I - "$1" "$2"
    else
        set -- uv run -q --with resvg_py --with pillow python -I - "$1" "$2"
    fi
    "$@" <<'PY'
import io, sys
import resvg_py
from PIL import Image
svg, out = sys.argv[1:3]
png = bytes(resvg_py.svg_to_bytes(svg_path=svg))
Image.open(io.BytesIO(png)).convert("RGB").save(out)
PY
}

case "${1:-all}" in
    ios|mac|all) ;;
    *) echo "Usage: $0 [ios|mac|all]" >&2; exit 2 ;;
esac
temp=$(mktemp -d)
trap 'rm -f "$temp/AppIcon.png"; rmdir "$temp"' EXIT
render_svg design/AppIcon.svg "$temp/AppIcon.png"
if [ "${1:-all}" != mac ]; then
    cp "$temp/AppIcon.png" Clauntty/Resources/Assets.xcassets/AppIcon.appiconset/AppIcon.png
fi
if [ "${1:-all}" != ios ]; then
    swift scripts/make-mac-icon.swift "$temp/AppIcon.png"
fi
