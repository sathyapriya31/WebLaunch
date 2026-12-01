#!/bin/sh
# REACH Depot — runs in Xcode Cloud right after the repo is cloned, before the build.
#
# Install: copy this folder into the app repo as `ci_scripts/`, next to the .xcworkspace
# (React Native: ios/ci_scripts/), then:  chmod +x ci_scripts/*.sh  &&  commit + push
#
# Each Xcode Cloud workflow needs two environment variables (Workflow → Environment):
#   DEPOT_URL       https://your-depot-domain   (plain; must be reachable from the internet)
#   DEPOT_CI_TOKEN  same value as DEPOT_CI_TOKEN in Depot's env   (mark as Secret)
# Optional:
#   DEPOT_XCODEPROJ path to the app's .xcodeproj, relative to the repo root, if the repo has
#                   more than one and the first one found is the wrong one.
#
# What it does:
#   0. Installs what the build needs: Node.js + JavaScript packages (React Native), then
#      CocoaPods (`pod install`). Xcode Cloud only clones the repo.
#   1. Asks Depot for this run's settings ($CI_BUILD_ID is the run id Depot started).
#   2. If a version was typed in Depot's build form, sets it as the app's version.
#   3. Tells Depot which version is being built, so the releases page shows it.
# Builds started outside Depot (from Xcode, or a webhook) skip steps 1–2 and still build.

set -eu

log() { echo "[depot] $*"; }

REPO="${CI_PRIMARY_REPOSITORY_PATH:-$(cd "$(dirname "$0")/.." && pwd)}"

# --- 0. Dependencies ---------------------------------------------------------------------
# Xcode Cloud clones the repo and nothing else: no Node.js, no node_modules, no Pods/.
# These run for every build (Depot or not), before anything that might exit early.
export HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_INSTALL_CLEANUP=1 HOMEBREW_NO_ENV_HINTS=1
# `find` that never looks inside dependency folders (node_modules alone holds many projects).
find_src() {
  dir=$1; shift
  find "$dir" -not -path "*/node_modules/*" -not -path "*/Pods/*" -not -path "*/Carthage/*" \
    -not -path "*/SourcePackages/*" "$@"
}

PODFILE=$(find_src "$REPO" -maxdepth 3 -name Podfile | head -n 1)
PODFILE_DIR=${PODFILE:+$(dirname "$PODFILE")}

# 0a. JavaScript packages (React Native). The Podfile runs `node` to find
#     react_native_pods.rb inside node_modules, so this must come before `pod install`.
if [ -f "$REPO/package.json" ]; then
  # Node: the version in .nvmrc / .node-version if there is one, otherwise the current release.
  NODE_MAJOR=$(cat "$REPO/.nvmrc" "$REPO/.node-version" 2>/dev/null | head -n 1 | sed -E 's/^v?([0-9]+).*/\1/' | grep -E '^[0-9]+$' || true)
  if [ -n "$NODE_MAJOR" ]; then
    log "Installing Node.js $NODE_MAJOR"
    brew install "node@$NODE_MAJOR" >/dev/null
    PATH="$(brew --prefix "node@$NODE_MAJOR")/bin:$PATH"
  elif ! command -v node >/dev/null; then
    log "Installing Node.js"
    brew install node >/dev/null
  fi
  export PATH
  log "Node $(node --version)"

  cd "$REPO"
  if [ -f yarn.lock ]; then
    if [ -f .yarnrc.yml ]; then
      corepack enable && yarn install --immutable          # Yarn 2+
    else
      command -v yarn >/dev/null || brew install yarn >/dev/null
      yarn install --frozen-lockfile                        # Yarn 1
    fi
  elif [ -f pnpm-lock.yaml ]; then
    corepack enable && pnpm install --frozen-lockfile
  elif [ -f package-lock.json ]; then
    # npm ci refuses when package-lock.json doesn't match package.json (e.g. a package was
    # added without committing the lock file). Fall back so the build still runs, but say so.
    if ! npm ci --no-audit --no-fund; then
      log "WARNING: package-lock.json is out of sync with package.json. Run 'npm install' and commit"
      log "         package-lock.json in the app repo. Falling back to 'npm install' for this build."
      npm install --no-audit --no-fund
    fi
  else
    npm install
  fi
  cd - >/dev/null
  log "JavaScript packages installed."

  # React Native's "Bundle React Native code and images" build phase finds node through
  # ios/.xcode.env.local; Xcode's build environment doesn't have Homebrew on its PATH.
  if [ -n "$PODFILE_DIR" ]; then
    echo "export NODE_BINARY=$(command -v node)" > "$PODFILE_DIR/.xcode.env.local"
  fi
fi

# 0b. CocoaPods. Pods/ isn't committed, so without this the archive fails with
#     "Unable to load contents of file list: '/Target Support Files/Pods-…'".
#     Homebrew's CocoaPods brings its own Ruby; Xcode Cloud's system Ruby is too old for
#     current Bundler, so a Gemfile's `bundle exec pod` isn't used here.
if [ -n "$PODFILE_DIR" ]; then
  REL="${PODFILE_DIR#"$REPO"}"; REL="${REL#/}"
  log "Installing CocoaPods dependencies in ${REL:-the repo root}"
  command -v pod >/dev/null || brew install cocoapods >/dev/null
  cd "$PODFILE_DIR"
  pod install
  cd - >/dev/null
  log "CocoaPods done."
fi

# --- Find the app project ---------------------------------------------------------------
if [ -n "${DEPOT_XCODEPROJ:-}" ]; then
  PROJ="$REPO/$DEPOT_XCODEPROJ"
else
  PROJ=$(find_src "$REPO" -maxdepth 3 -name "*.xcodeproj" | head -n 1)
fi
PBXPROJ="$PROJ/project.pbxproj"
if [ ! -f "$PBXPROJ" ]; then
  log "No .xcodeproj found under $REPO (set DEPOT_XCODEPROJ). Skipping Depot steps."
  exit 0
fi
log "Project: ${PROJ#"$REPO"/}"

# Info.plist files that hard-code the version instead of using $(MARKETING_VERSION).
literal_plists() {
  # node_modules holds many third-party projects; never read or rewrite their plists.
  find_src "$REPO" -name "Info.plist" -not -path "*/.build/*" -not -path "*/build/*" | while read -r plist; do
    v=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$plist" 2>/dev/null || true)
    case "$v" in "" | *'$('*) ;; *) echo "$plist" ;; esac
  done
}

current_version() {
  v=$(grep -m 1 -E 'MARKETING_VERSION = ' "$PBXPROJ" | sed -E 's/.*MARKETING_VERSION = "?([^";]*)"?;.*/\1/')
  if [ -z "$v" ]; then
    p=$(literal_plists | head -n 1)
    [ -n "$p" ] && v=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$p")
  fi
  echo "$v"
}

# --- 1. Ask Depot for this run's settings -----------------------------------------------
if [ -z "${DEPOT_URL:-}" ] || [ -z "${DEPOT_CI_TOKEN:-}" ] || [ -z "${CI_BUILD_ID:-}" ]; then
  log "DEPOT_URL / DEPOT_CI_TOKEN / CI_BUILD_ID not set. Building without Depot."
  exit 0
fi

ENDPOINT="${DEPOT_URL%/}/api/ci/builds/$CI_BUILD_ID"
SETTINGS=$(mktemp)
STATUS=$(curl -sS --max-time 20 --retry 2 -o "$SETTINGS" -w "%{http_code}" \
  -H "Authorization: Bearer $DEPOT_CI_TOKEN" "$ENDPOINT" || echo "000")

case "$STATUS" in
  200) ;;
  404) log "Run $CI_BUILD_ID wasn't started from Depot. Building without Depot."; exit 0 ;;
  401) log "Depot rejected DEPOT_CI_TOKEN. It must match DEPOT_CI_TOKEN in Depot's env."; exit 1 ;;
  *)   log "Couldn't reach Depot at $DEPOT_URL (HTTP $STATUS). Building without Depot settings."; exit 0 ;;
esac

setting() { grep -m 1 "^$1=" "$SETTINGS" | cut -d= -f2-; }
OVERRIDE=$(setting version_override)
WANTED=$(setting version)
log "Depot build $(setting build_id): $(setting export_method) · $(setting server) · $(setting channel)"

# --- 2. Apply the version override ------------------------------------------------------
if [ "$OVERRIDE" = "true" ] && [ -n "$WANTED" ]; then
  log "Setting app version to $WANTED (from Depot's build form)"
  # Every target (app + extensions) must share the version, or App Store Connect rejects it.
  sed -i '' -E "s/MARKETING_VERSION = [^;]*;/MARKETING_VERSION = $WANTED;/g" "$PBXPROJ"
  literal_plists | while read -r plist; do
    /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $WANTED" "$plist"
    log "  updated ${plist#"$REPO"/}"
  done
  if [ "$(current_version)" != "$WANTED" ]; then
    log "Couldn't set the version to $WANTED. Failing so the build isn't published with the wrong version."
    exit 1
  fi
fi

# --- 3. Report the version being built --------------------------------------------------
VERSION=$(current_version)
if [ -n "$VERSION" ]; then
  log "Building version $VERSION (build number $CI_BUILD_NUMBER)"
  curl -sS --max-time 20 --retry 2 -o /dev/null -X PATCH \
    -H "Authorization: Bearer $DEPOT_CI_TOKEN" -H "Content-Type: application/json" \
    -d "{\"version\":\"$VERSION\"}" "$ENDPOINT" \
    || log "Couldn't report the version to Depot (the build continues)."
else
  log "Couldn't read the app version from the project; Depot will show the build number only."
fi

rm -f "$SETTINGS"
