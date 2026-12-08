#!/bin/bash
# Publishes a new roxy++ version: GitHub code + release + Homebrew tap, then (optionally) updates this Mac.
#
# Usage:
#   bash release.sh 1.3 "What changed in this version"
#   YES=1 bash release.sh 1.3 "…"     (no confirmation question)
#
# Commit your code changes first. If dist/roxy++-<version>.dmg already exists it is reused;
# set REBUILD=1 to build it again. The tap folder defaults to ~/Downloads/dev/homebrew-tap (override with TAP_DIR).
set -euo pipefail
cd "$(dirname "$0")"

VERSION="${1:-}"
if [ -z "${VERSION}" ]; then
  echo "Usage: bash release.sh <version> \"release notes\""
  exit 1
fi
NOTES="${2:-roxy++ ${VERSION}}"
REPO="vadimwa/roxy-plus-plus"
TAP="${TAP_DIR:-$HOME/Downloads/dev/homebrew-tap}"
CASK="${TAP}/Casks/roxy-plus-plus.rb"
BUILT="dist/roxy++-${VERSION}.dmg"
ASSET="dist/roxy-plus-plus-${VERSION}.dmg"

fail() { echo "✗ $*"; exit 1; }

# ---------- Checks ----------
command -v gh >/dev/null || fail "GitHub CLI missing. Install it with: brew install gh"
gh auth status >/dev/null 2>&1 || fail "Not logged in to GitHub. Run: gh auth login"
# Always publish as the repo owner, whichever gh account is active (GH_USER overrides).
GH_TOKEN="$(gh auth token -u "${GH_USER:-vadimwa}" 2>/dev/null)" \
  || fail "GitHub account ${GH_USER:-vadimwa} isn't signed in. Run: gh auth login"
export GH_TOKEN
[ -f "${CASK}" ] || fail "Can't find the tap's cask file at ${CASK}"
git diff --quiet && git diff --cached --quiet || fail "You have uncommitted changes in $(pwd). Commit them first."
git -C "${TAP}" diff --quiet || fail "You have uncommitted changes in ${TAP}. Commit or discard them first."
if gh release view "v${VERSION}" --repo "${REPO}" >/dev/null 2>&1; then
  fail "Release v${VERSION} already exists on GitHub. Pick a new version number."
fi

# ---------- Build ----------
if [ ! -f "${BUILT}" ] || [ "${REBUILD:-0}" = "1" ]; then
  echo "▸ Building roxy++ ${VERSION}…"
  VERSION="${VERSION}" bash make-installer.sh >/dev/null
fi
cp "${BUILT}" "${ASSET}"
SHA="$(shasum -a 256 "${ASSET}" | cut -d' ' -f1)"

echo ""
echo "About to publish roxy++ ${VERSION}:"
echo "  • push code to github.com/${REPO}"
echo "  • create release v${VERSION} with $(basename "${ASSET}")"
echo "  • update the Homebrew tap (sha256 ${SHA:0:12}…)"
echo "  • notes: ${NOTES}"
if [ "${YES:-0}" != "1" ]; then
  read -r -p "Publish? [y/N] " answer || answer=""
  [[ "${answer}" =~ ^[Yy]$ ]] || { echo "Cancelled. Nothing was published. (Set YES=1 to skip this question.)"; exit 0; }
fi

# ---------- 1. Code ----------
echo "▸ Pushing code…"
git push

# ---------- 2. Release ----------
echo "▸ Creating GitHub release v${VERSION}…"
gh release create "v${VERSION}" "${ASSET}" --repo "${REPO}" --title "roxy++ ${VERSION}" --notes "${NOTES}"

# ---------- 3. Homebrew tap ----------
echo "▸ Updating Homebrew tap…"
git -C "${TAP}" pull -q --ff-only
sed -i '' -e "s/^  version \".*\"/  version \"${VERSION}\"/" \
          -e "s/^  sha256 \".*\"/  sha256 \"${SHA}\"/" "${CASK}"
if ! git -C "${TAP}" diff --quiet; then
  git -C "${TAP}" commit -qam "roxy-plus-plus ${VERSION}"
fi
git -C "${TAP}" push -q

echo ""
echo "✓ roxy++ ${VERSION} is published."
echo "  https://github.com/${REPO}/releases/tag/v${VERSION}"

# ---------- 4. Update this Mac (optional) ----------
echo ""
read -r -p "Update roxy++ on this Mac now? It will quit roxy++ first — save your work. [y/N] " answer || answer=""
if [[ "${answer}" =~ ^[Yy]$ ]]; then
  osascript -e 'tell application "roxy++" to quit' >/dev/null 2>&1 || true
  sleep 2
  brew update -q
  brew upgrade --cask roxy-plus-plus || brew install --cask --force vadimwa/tap/roxy-plus-plus
  xattr -dr com.apple.quarantine "/Applications/roxy++.app"
  echo "✓ roxy++ ${VERSION} installed. Opening it…"
  open -a "/Applications/roxy++.app"
fi
