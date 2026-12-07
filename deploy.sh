#!/bin/bash
# deploy.sh — Deploy cv-site to VPS (anvart.ru)
# Usage: bash deploy.sh
#
# Stages the site's public files in /home/anvar/5D/cv-site/.

set -e

SCRIPT_DIR="$(dirname "$0")"
TARGET_DIR="/home/anvar/5D/cv-site"

# Deployable files (same as what goes into Docker image)
FILES=(
    index.html
    automation.html
    site-metrics.js
    robots.txt
    sitemap.xml
    photo.png
    photo.webp
    og-image.png
    og-image-v3.png
    cv-tukhvatullin.pdf
    favicon.png
    favicon-120.png
    favicon.svg
    apple-touch-icon.png
)

DIRS=(
    fonts
)

echo "=== Обновление файлов в $TARGET_DIR ==="

# Copy individual files
for f in "${FILES[@]}"; do
    if [ -f "$SCRIPT_DIR/$f" ]; then
        cp "$SCRIPT_DIR/$f" "$TARGET_DIR/$f"
        echo "  $f"
    else
        echo "  SKIP: $f (not found)"
    fi
done

# Copy directories
for d in "${DIRS[@]}"; do
    if [ -d "$SCRIPT_DIR/$d" ]; then
        cp -r "$SCRIPT_DIR/$d" "$TARGET_DIR/"
        echo "  $d/"
    fi
done

echo ""
echo "=== Файлы скопированы в $TARGET_DIR ==="
echo ""
echo "Для публикации перенесите перечисленные файлы и fonts/ в /opt/mercurius/cv-site/ на VPS."
echo "В /opt/mercurius соберите и обновите сервис cv-site."
