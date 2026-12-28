#!/usr/bin/env bash
# Assemble immutable dependency snapshots alongside a copy of the current source.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
dest=${1:?usage: prepare-release.sh NEW_DIRECTORY}
mkdir "$dest"
dest=$(cd "$dest" && pwd)
mkdir -p "$dest/Neton/neton/scripts" "$dest/NewGate"
while read -r repo sha; do
    [[ ( $repo =~ ^neton-application-[a-z-]+$ || $repo == geolite4k || $repo == neton-ai ) && $sha =~ ^[a-f0-9]{40}$ ]] || exit 2
    org=neton-application
    if [[ $repo == geolite4k || $repo == neton-ai ]]; then
        org=netonframework
    fi
    source_dir=
    for base in "${NETON_SOURCES:-$root/../neton-application}" "$root/../Neton"; do
        if git -C "$base/$repo" cat-file -e "$sha^{commit}" 2>/dev/null; then
            source_dir="$base/$repo"
            break
        fi
    done
    if [[ -z $source_dir ]]; then
        source_dir="$dest/.git-cache/$repo"
        git init -q "$source_dir"
        git -C "$source_dir" fetch --quiet --depth=1 "https://github.com/$org/$repo.git" "$sha"
    fi
    mkdir "$dest/Neton/$repo"
    git -C "$source_dir" archive "$sha" > "$dest/sources.tar"
    tar -xf "$dest/sources.tar" -C "$dest/Neton/$repo"
    rm "$dest/sources.tar"
done < "$root/deploy/dependencies.lock"
cp "$root/netonapi-backend/gradle/embed-migration-resources.gradle.kts" "$dest/Neton/neton/scripts/"
# Only files tracked by the product repositories or new, non-ignored source files.
for repo in . netonapi-backend netonapi-frontend netonapi-client; do
    mkdir -p "$dest/NewGate/$repo"
    (cd "$root/$repo" && git ls-files -z --cached --others --exclude-standard -- . ':!.env' ':!**/.env' ':!**/.env.local' ':!**/*.pem' ':!**/*.key' |
        rsync --from0 --files-from=- -a ./ "$dest/NewGate/$repo/")
    printf '%s %s\n' "$repo" "$(git -C "$root/$repo" rev-parse HEAD)" >> "$dest/source-revisions.txt"
done
python3 "$dest/NewGate/netonapi-backend/scripts/prepare-infra-tests.py"
python3 "$dest/NewGate/scripts/check-release.py"
echo "$dest/NewGate"
