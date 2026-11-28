#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

usage() {
  cat <<'EOF'
Usage: ./scripts/release.sh [patch|minor|major|X.Y.Z] [options]

Options:
  --dry-run     Validate and show what would change without editing, committing, or pushing
  --no-push     Commit and tag locally without pushing to origin
  --skip-tests  Skip `gleam test` (still runs format, check, docs, and docgraph)
  -h, --help    Show this help

If no version/bump is given:
  - If v<current_version> is not tagged yet, releases <current_version> (e.g. initial 0.1.0).
  - Otherwise bumps patch.
EOF
}

BUMP=""
DRY_RUN=0
NO_PUSH=0
SKIP_TESTS=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) DRY_RUN=1; shift ;;
    --no-push) NO_PUSH=1; shift ;;
    --skip-tests) SKIP_TESTS=1; shift ;;
    -h|--help) usage; exit 0 ;;
    -*)
      echo "Unknown option: $1" >&2
      usage >&2
      exit 1
      ;;
    *)
      if [[ -n "$BUMP" ]]; then
        echo "Unexpected extra argument: $1" >&2
        usage >&2
        exit 1
      fi
      BUMP="$1"
      shift
      ;;
  esac
done

current_version="$(sed -nE 's/^version = "([0-9]+\.[0-9]+\.[0-9]+)"$/\1/p' gleam.toml)"
if [[ -z "$current_version" ]]; then
  echo "Could not parse version from gleam.toml" >&2
  exit 1
fi

IFS='.' read -r cur_major cur_minor cur_patch <<<"$current_version"

if [[ -z "$BUMP" ]]; then
  if git rev-parse -q --verify "refs/tags/v${current_version}" >/dev/null 2>&1; then
    BUMP="patch"
  else
    BUMP="$current_version"
  fi
fi

case "$BUMP" in
  patch) next_version="${cur_major}.${cur_minor}.$((cur_patch + 1))" ;;
  minor) next_version="${cur_major}.$((cur_minor + 1)).0" ;;
  major) next_version="$((cur_major + 1)).0.0" ;;
  *)
    if [[ ! "$BUMP" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      echo "Invalid version or bump: $BUMP (expected patch, minor, major, or X.Y.Z)" >&2
      exit 1
    fi
    next_version="$BUMP"
    ;;
esac

tag="v${next_version}"
today="$(date +%Y-%m-%d)"

echo "Current version : ${current_version}"
echo "Target release  : ${next_version} (tag ${tag})"

if git rev-parse -q --verify "refs/tags/${tag}" >/dev/null 2>&1; then
  echo "Tag ${tag} already exists." >&2
  exit 1
fi

branch="$(git rev-parse --abbrev-ref HEAD)"
if [[ "$branch" != "main" && "$DRY_RUN" -eq 0 ]]; then
  echo "Refusing to release from branch '${branch}'. Switch to 'main' first." >&2
  exit 1
fi

if [[ -n "$(git status --porcelain)" && "$DRY_RUN" -eq 0 ]]; then
  echo "Working tree is dirty. Commit or stash changes before releasing." >&2
  exit 1
fi

if git remote get-url origin >/dev/null 2>&1; then
  git fetch --quiet origin main --tags
  behind="$(git rev-list --count HEAD..origin/main)"
  if [[ "$behind" -gt 0 && "$DRY_RUN" -eq 0 ]]; then
    echo "Local main is ${behind} commit(s) behind origin/main. Pull/rebase first." >&2
    exit 1
  fi
fi

echo "==> Running fast checks..."
gleam format --check src test
gleam check
gleam docs build >/dev/null
if command -v docgraph >/dev/null 2>&1; then
  docgraph check .
fi

if [[ "$SKIP_TESTS" -eq 0 ]]; then
  echo "==> Ensuring SurrealDB container is running..."
  docker compose up -d
  ready=0
  for _ in $(seq 1 30); do
    if curl -sf http://127.0.0.1:8200/health >/dev/null 2>&1; then
      ready=1
      break
    fi
    sleep 0.5
  done
  if [[ "$ready" -ne 1 ]]; then
    echo "SurrealDB did not become reachable on 127.0.0.1:8200" >&2
    exit 1
  fi
  echo "==> Running gleam test..."
  gleam test
fi

if [[ "$DRY_RUN" -eq 1 ]]; then
  echo ""
  echo "[dry-run] All checks passed."
  echo "[dry-run] Would set gleam.toml version -> ${next_version}"
  echo "[dry-run] Would update CHANGELOG.md heading -> ## ${next_version} - ${today}"
  echo "[dry-run] Would commit 'chore: release ${next_version}', tag '${tag}', and push to origin."
  exit 0
fi

# Update gleam.toml
if [[ "$next_version" != "$current_version" ]]; then
  sed -i -E "s/^version = \"${current_version}\"$/version = \"${next_version}\"/" gleam.toml
fi

# Update CHANGELOG.md
if grep -qE "^## ${next_version} \(not released\)$" CHANGELOG.md; then
  sed -i -E "s/^## ${next_version} \(not released\)$/## ${next_version} - ${today}/" CHANGELOG.md
elif grep -qE "^## \[?Unreleased\]?$" CHANGELOG.md; then
  awk -v ver="$next_version" -v dt="$today" '
    !done && /^## \[?Unreleased\]?$/ {
      print "## Unreleased"
      print ""
      print "## " ver " - " dt
      done = 1
      next
    }
    { print }
  ' CHANGELOG.md > CHANGELOG.md.tmp
  mv CHANGELOG.md.tmp CHANGELOG.md
elif ! grep -qE "^## ${next_version}(\s|$)" CHANGELOG.md; then
  last_tag="$(git describe --tags --abbrev=0 2>/dev/null || true)"
  if [[ -n "$last_tag" ]]; then
    notes="$(git log "${last_tag}..HEAD" --no-merges --pretty=format:'- %s' | grep -vE '^- chore: release ' || true)"
  else
    notes="$(git log --no-merges --pretty=format:'- %s' | grep -vE '^- chore: release ' || true)"
  fi
  if [[ -z "$notes" ]]; then
    notes="- Release ${next_version}."
  fi
  {
    head -n 1 CHANGELOG.md
    echo ""
    echo "## ${next_version} - ${today}"
    echo ""
    echo "$notes"
    tail -n +2 CHANGELOG.md
  } > CHANGELOG.md.tmp
  mv CHANGELOG.md.tmp CHANGELOG.md
fi

if command -v codegraph >/dev/null 2>&1 && [[ -d .codegraph ]]; then
  codegraph sync >/dev/null 2>&1 || true
fi

git add gleam.toml CHANGELOG.md
if git diff --cached --quiet; then
  echo "No file changes to commit for ${next_version}; tagging current HEAD."
else
  git commit -m "chore: release ${next_version}"
fi

git tag -a "$tag" -m "Release ${next_version}"

if [[ "$NO_PUSH" -eq 0 ]]; then
  git push origin main
  git push origin "$tag"
  echo ""
  echo "Released ${tag}! Watch CI/Hex publish with:"
  echo "  gh run list -R danceinthefake/blessing-surreal --limit 3"
else
  echo ""
  echo "Tagged ${tag} locally (--no-push). Push when ready:"
  echo "  git push origin main && git push origin ${tag}"
fi
