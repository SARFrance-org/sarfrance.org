#!/bin/bash
# Hook Kiro « Hugo Version Sync Check » (déclenché en début de session).
#
# Compare la version Hugo locale à celle épinglée sur origin/main
# (deploy.yml, preview.yml, Makefile). Si la version locale est plus récente :
#   1. crée un worktree temporaire sur une branche chore/bump-hugo-<version>
#      à partir de origin/main (la copie de travail courante n'est pas touchée) ;
#   2. lance `make bump-hugo-ci` ;
#   3. si des fichiers ont changé : commit, push, pull request, fusion (squash).
#
# La version CI n'est jamais rétrogradée : si Hugo local est plus ancien, le
# script le signale seulement. Les erreurs sont affichées sans faire échouer
# le hook (sortie 0) pour que le message parvienne à l'agent.
#
# Variable de test : HUGO_SYNC_DRY_RUN=1 s'arrête avant le push.

set -u

say() { printf '%s\n' "$*"; }

ROOT=$(git rev-parse --show-toplevel 2>/dev/null) || { say "⚠  Pas un dépôt git — vérification ignorée"; exit 0; }
cd "$ROOT" || exit 0

LOCAL=$(hugo version 2>/dev/null | sed -n 's/^hugo v\([0-9][0-9.]*\).*/\1/p')
if [ -z "$LOCAL" ]; then
  say "⚠  Hugo introuvable en local — vérification ignorée"
  exit 0
fi

if ! git fetch --quiet origin main 2>/dev/null; then
  say "⚠  git fetch origin main impossible — vérification ignorée"
  exit 0
fi

ci_version() { git show "origin/main:$1" 2>/dev/null | grep -m1 'HUGO_VERSION:' | grep -oE '[0-9]+\.[0-9]+\.[0-9]+'; }
DEPLOY=$(ci_version .github/workflows/deploy.yml)
PREVIEW=$(ci_version .github/workflows/preview.yml)
MAKEFILE=$(git show origin/main:Makefile 2>/dev/null | sed -n -E 's/^HUGO_VERSION_CI[[:space:]]*:=[[:space:]]*([0-9.]+).*/\1/p')

say "Hugo local :             $LOCAL"
say "origin/main deploy.yml : ${DEPLOY:-?}"
say "origin/main preview.yml: ${PREVIEW:-?}"
say "origin/main Makefile :   ${MAKEFILE:-?}"
say ""

if [ "$LOCAL" = "$DEPLOY" ] && [ "$LOCAL" = "$PREVIEW" ] && [ "$LOCAL" = "$MAKEFILE" ]; then
  say "✅ Versions Hugo alignées sur origin/main"
  exit 0
fi

HIGHEST=$(printf '%s\n' "$LOCAL" "$DEPLOY" "$PREVIEW" "$MAKEFILE" | grep . | sort -V | tail -1)
if [ "$HIGHEST" != "$LOCAL" ]; then
  say "⚠  Hugo local ($LOCAL) plus ancien que la CI ($HIGHEST) : pas de PR. Lancez 'make update-hugo'."
  exit 0
fi

BRANCH="chore/bump-hugo-$LOCAL"
TITLE="chore(deps): Bump Hugo version to $LOCAL"

merge_pr() {
  if gh pr merge "$1" --squash >/dev/null 2>&1; then
    say "✅ PR fusionnée dans main : $1"
    git fetch --quiet origin main 2>/dev/null
    git fetch --quiet origin main:main 2>/dev/null   # avance main en local si possible (fast-forward)
    git branch -D "$BRANCH" >/dev/null 2>&1
    say "   La branche courante ($(git branch --show-current)) n'inclut pas encore ce changement : git rebase origin/main"
  else
    say "❌ Fusion impossible, à faire à la main : $1"
  fi
}

# Une PR déjà ouverte pour cette version (tentative précédente) : la fusionner.
EXISTING=$(gh pr list --head "$BRANCH" --state open --json url -q '.[0].url' 2>/dev/null)
if [ -n "$EXISTING" ]; then
  say "ℹ  PR déjà ouverte pour Hugo $LOCAL"
  [ "${HUGO_SYNC_DRY_RUN:-}" = 1 ] && { say "(dry run) fusion ignorée"; exit 0; }
  merge_pr "$EXISTING"
  exit 0
fi

TMP=$(mktemp -d)
WT="$TMP/wt"
cleanup() { git worktree remove --force "$WT" >/dev/null 2>&1; rm -rf "$TMP"; }
trap cleanup EXIT

if ! git worktree add --quiet -B "$BRANCH" "$WT" origin/main 2>/dev/null; then
  say "❌ Création du worktree impossible ($BRANCH)"
  exit 0
fi

if ! (cd "$WT" && make --no-print-directory bump-hugo-ci >/dev/null); then
  say "❌ make bump-hugo-ci a échoué"
  exit 0
fi

if git -C "$WT" diff --quiet; then
  say "✅ Aucun fichier modifié par make bump-hugo-ci — rien à livrer"
  exit 0
fi

say "📝 Fichiers modifiés : $(git -C "$WT" diff --name-only | tr '\n' ' ')"
git -C "$WT" commit --quiet -am "$TITLE" || { say "❌ Commit impossible"; exit 0; }

if [ "${HUGO_SYNC_DRY_RUN:-}" = 1 ]; then
  say "(dry run) commit créé sur $BRANCH, push / PR / fusion ignorés"
  git -C "$WT" log --oneline -1
  git -C "$WT" show --stat --format= HEAD
  cleanup; git branch -D "$BRANCH" >/dev/null 2>&1
  exit 0
fi

if ! git -C "$WT" push --quiet -u origin "$BRANCH" 2>/dev/null; then
  say "❌ Push de $BRANCH impossible"
  exit 0
fi

BODY="Alignement de la version Hugo épinglée en CI (deploy.yml, preview.yml, Makefile) sur la version locale $LOCAL.

PR créée et fusionnée automatiquement par le hook Kiro « Hugo Version Sync Check » (scripts/hugo-ci-sync.sh)."
URL=$(cd "$WT" && gh pr create --base main --head "$BRANCH" --title "$TITLE" --body "$BODY" 2>/dev/null | tail -1)
if [ -z "$URL" ]; then
  say "❌ Création de la PR impossible (branche $BRANCH poussée)"
  exit 0
fi
say "🔀 PR ouverte : $URL"

cleanup
merge_pr "$URL"
exit 0
