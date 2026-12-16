#!/usr/bin/env bash
# shellcheck disable=SC2015,SC2016,SC2088 # ok/warn/bad/log always succeed; "~/" and "$" in messages are meant literally
# Puts cpanel-deploy into a project, or updates it there:  ./install.sh /path/to/project
# Tool files are replaced; the project's own files (project.json, env.example, clients/) are kept.
set -euo pipefail
SRC="$(cd "$(dirname "$0")" && pwd)"
DEST="${1:?usage: install.sh /path/to/project}"
[[ -d "$DEST" ]] || { echo "no folder $DEST"; exit 1; }
D="$DEST/deploy"
mkdir -p "$D/server" "$D/clients"
cp "$SRC/client/deploy.ps1" "$D/deploy.ps1"
cp "$SRC"/server/{cron.sh,activate.sh,preflight.sh,manifest.php,db.php} "$D/server/"
chmod 755 "$D"/server/*.sh
cp "$SRC/templates/client.example.json" "$D/clients/client.example.json"
cp "$SRC/templates/gitignore" "$D/.gitignore"
cp "$SRC/templates/gitattributes" "$D/.gitattributes"
cp "$SRC/VERSION" "$D/VERSION"
cp "$SRC/LICENSE" "$D/LICENSE-cpanel-deploy.txt"
[[ -f "$D/project.json" ]] || { cp "$SRC/templates/project.json" "$D/project.json"; echo "created deploy/project.json: fill it in"; }
[[ -f "$D/env.example" ]] || { cp "$SRC/templates/env.example" "$D/env.example"; echo "created deploy/env.example: adjust it"; }
cat > "$D/README.md" <<MD
# Deploying this app

This folder is cpanel-deploy $(cat "$SRC/VERSION").
Do not edit \`deploy.ps1\` or \`server/\` here: update them with cpanel-deploy's \`install\` script.

- \`project.json\`: what this app needs (in Git)
- \`clients/<name>.json\`: one server each (not in Git)
- \`.\\deploy\\deploy.ps1 -Client <name> -Setup\`, then \`-Check\`, then \`.\\deploy\\deploy.ps1 -Client <name>\`
MD
# release archives and downloaded database backups (customer data) never go into Git
touch "$DEST/.gitignore"
for line in /dist/ /backups/; do grep -qxF "$line" "$DEST/.gitignore" || printf '%s\n' "$line" >> "$DEST/.gitignore"; done
echo "cpanel-deploy $(cat "$SRC/VERSION") installed in $D"
