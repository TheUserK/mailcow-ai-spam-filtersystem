#!/bin/bash
set -e

echo "================================================"
echo "  Mailcow AI Spam Filter - Uninstaller"
echo "================================================"
echo ""

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

if [[ $EUID -ne 0 ]]; then
   echo -e "${RED}Error: Run as root${NC}"
   exit 1
fi

# Find mailcow directory
MAILCOW_DIR=""
if [[ -f "./mailcow.conf" ]]; then
    MAILCOW_DIR="$(pwd)"
else
    for dir in /opt/mailcow-dockerized /opt/mailcow; do
        [[ -f "$dir/mailcow.conf" ]] && MAILCOW_DIR="$dir" && break
    done
fi

if [[ -z "$MAILCOW_DIR" ]]; then
    echo -e "${RED}Error: Mailcow not found${NC}"
    exit 1
fi

cd "$MAILCOW_DIR" || exit 1

read -p "Remove AI Spam Filter? (y/N): " confirm
[[ ! $confirm =~ ^[Yy]$ ]] && exit 0

if docker compose version &> /dev/null; then
    COMPOSE_CMD="docker compose"
else
    COMPOSE_CMD="docker-compose"
fi

# Stop container
$COMPOSE_CMD stop ai-checker 2>/dev/null || true

# Remove dofile() loader from rspamd.local.lua (v2)
if [[ -f "data/conf/rspamd/lua/rspamd.local.lua" ]]; then
    sed -i '/-- AI Content Filter loader/d' data/conf/rspamd/lua/rspamd.local.lua
    sed -i '/ai-content-filter.lua/d' data/conf/rspamd/lua/rspamd.local.lua
    echo -e "${GREEN}[OK]${NC} Old rspamd loader line removed"
fi

# Remove filter lua files
rm -f data/conf/rspamd/plugins.d/ai-content-filter.lua
if [[ -f "data/conf/rspamd/rspamd.conf.local" ]]; then
    sed -i '/"ai-content-filter" {/,/^}/d' data/conf/rspamd/rspamd.conf.local
fi
rm -f data/conf/rspamd/lua/ai-content-filter.lua
rm -f data/conf/rspamd/lua/ai-filter-settings.lua
rm -f data/conf/rspamd/lua/ai-filter-whitelist.map
rm -f data/conf/rspamd/custom/ai-filter-tlds.map data/conf/rspamd/ai-filter-tlds.map
# Aeltere Fassungen hatten die TLD-Regel an mailcows multimap.conf angehaengt.
if grep -qs "AI_FILTER_FISHY_TLD" data/conf/rspamd/local.d/multimap.conf; then
    sed -i '/^# Punktaufschlag fuer Absender auf Wegwerf-Topleveldomains/,/^AI_FILTER_FISHY_TLD[[:space:]]*{/{/^AI_FILTER_FISHY_TLD/!d}' data/conf/rspamd/local.d/multimap.conf
    sed -i '/^AI_FILTER_FISHY_TLD[[:space:]]*{/,/^}/d' data/conf/rspamd/local.d/multimap.conf
fi
echo -e "${GREEN}[OK]${NC} Lua filter files removed"

# Clean groups.conf (v2 and v1)
if [[ -f "data/conf/rspamd/local.d/groups.conf" ]]; then
    sed -i '/group "ai_filter"/,/^}/d' data/conf/rspamd/local.d/groups.conf
    echo -e "${GREEN}[OK]${NC} Groups config cleaned"
fi

# Remove PHP scripts + config leftovers. Any of these can hold your API key:
# ai-mail-checker.php as of v3, provider.conf and profiles/ once a provider
# was switched, config.ini on pre-v3 installs.
read -p "Delete ai-mail-checker.php, router.php, provider.conf, second-opinion.conf and profiles (contain your API key)? (y/N): " delete_php
if [[ $delete_php =~ ^[Yy]$ ]]; then
    rm -f data/ai-checker/*.php
    rm -f data/ai-checker/config.ini
    rm -f data/ai-checker/provider.conf
    rm -f data/ai-checker/second-opinion.conf
    rm -rf data/ai-checker/profiles
    rm -f data/ai-checker/Dockerfile
    echo -e "${GREEN}[OK]${NC} PHP scripts and config deleted"
else
    echo -e "${YELLOW}[INFO]${NC} PHP scripts, provider.conf and profiles preserved (contain your API key)"
fi

rm -f data/ai-checker/trusted_sender_profiles.json.example
rm -f data/ai-checker/feedback-import.php data/ai-checker/feedback_exclude.txt.example data/ai-checker/second-opinion.php
rm -f data/ai-checker/feedback_exclude.txt
rm -f data/ai-checker/trusted_sender_profiles.json
rm -f data/ai-checker/business_context.json
rm -f data/ai-checker/brand_domains.txt
rm -f data/ai-checker/domain_ranks.sqlite
rm -f data/ai-checker/local_domains.json
rm -f data/ai-checker/update.conf
# Warteschlange der Zweitmeinung: enthaelt Mailinhalte, gehoert nie
# aufgehoben - auch wenn die Logs bleiben sollen.
rm -rf data/logs/ai-checker/second-opinion

rmdir data/ai-checker 2>/dev/null || true

read -p "Delete logs? (y/N): " delete_logs
if [[ $delete_logs =~ ^[Yy]$ ]]; then
    rm -rf data/logs/ai-checker
    echo -e "${GREEN}[OK]${NC} Logs deleted"
fi

# Remove system scripts
rm -f /usr/local/bin/ai-filter-*.sh
rm -f /etc/logrotate.d/ai-filter
# Ohne das laufen die Cron-Eintraege weiter und rufen geloeschte Skripte
# auf - taeglich eine Fehlermail an root, ohne erkennbaren Absender.
rm -f /etc/cron.d/ai-filter-report /etc/cron.d/ai-filter-brands /etc/cron.d/ai-filter-context /etc/cron.d/ai-filter-rank /etc/cron.d/ai-filter-image /etc/cron.d/ai-filter-feedback /etc/cron.d/ai-filter-domains /etc/cron.d/ai-filter-version /etc/cron.d/ai-filter-second
docker image rm mailcow-ai-checker:rollback >/dev/null 2>&1 || true
echo -e "${GREEN}[OK]${NC} Scripts and cron entries removed"

read -p "Restart Rspamd? (y/N): " restart
[[ $restart =~ ^[Yy]$ ]] && $COMPOSE_CMD restart rspamd-mailcow

echo ""
echo -e "${GREEN}Uninstallation complete${NC}"
echo ""
echo "Note: docker-compose.override.yml was NOT removed."
echo "Remove manually if no other services use it:"
echo "  rm $MAILCOW_DIR/docker-compose.override.yml"
echo ""
