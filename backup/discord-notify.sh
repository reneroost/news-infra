# shellcheck shell=bash
# Sourced by news-db-backup.sh and backup.sh: posts one embed to the backup Discord channel.
# The webhook is kept out of the scripts, because backup.sh commits them to GitHub. Each of the
# two users that run them has its own copy.
#
# send_discord COLOR TITLE MESSAGE
#   Colours: 3066993 green (success), 16753920 orange (warning), 15158332 red (failure).
#   Never fails: a notification problem is logged and the calling backup carries on, even
#   under set -e.

DISCORD_WEBHOOK_FILE="$HOME/.config/backup/discord-webhook"

send_discord() {
    local color=$1 title=$2 message=$3 webhook payload
    webhook="$(cat "$DISCORD_WEBHOOK_FILE" 2>/dev/null || true)"
    if [ -z "$webhook" ]; then
        echo "[$(date)] WARNING: no webhook in $DISCORD_WEBHOOK_FILE, Discord notification skipped." >&2
        return 0
    fi

    # jq escapes the text, so a quote or newline in a message cannot break the JSON.
    payload=$(jq -n --arg title "$title" --arg description "$message" \
        --argjson color "$color" --arg timestamp "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
        '{embeds: [{title: $title, description: $description, color: $color, timestamp: $timestamp}]}') \
        || { echo "[$(date)] WARNING: could not build the Discord message." >&2; return 0; }

    # -sS: no progress meter in the log, errors still shown. --fail: a rejected message
    # (e.g. a revoked webhook answering 404) counts as a failure and is logged.
    curl -sS --fail -o /dev/null --max-time 15 -H "Content-Type: application/json" \
        -X POST -d "$payload" "$webhook" \
        || echo "[$(date)] WARNING: Discord notification failed." >&2
    return 0
}
