#!/bin/bash
set -e

echo "================================================"
echo "  Mailcow AI Spam Filter - Installer v2.0"
echo "================================================"
echo ""

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# === HELPER FUNCTIONS ===

detect_mailcow_dir() {
    # 1. Check current directory
    [[ -f "./mailcow.conf" ]] && echo "$(pwd)" && return 0
    # 2. Check common paths
    for dir in /opt/mailcow-dockerized /opt/mailcow; do
        [[ -f "$dir/mailcow.conf" ]] && echo "$dir" && return 0
    done
    return 1
}

detect_compose_cmd() {
    if docker compose version &> /dev/null; then
        echo "docker compose"
    elif docker-compose version &> /dev/null; then
        echo "docker-compose"
    else
        return 1
    fi
}

# Fehlende, optionale Kommandozeilenwerkzeuge einmalig gesammelt anbieten,
# statt an drei verschiedenen Stellen im Skript einzeln nachzufragen. Nichts
# davon ist fuer die Kerninstallation zwingend - fehlt eins, laufen nur die
# jeweiligen Zusatzfunktionen (Unternehmenskontext, Domain-Rang-Datenbank)
# spaeter ohne Daten weiter, siehe deren eigene command-v-Pruefungen.
offer_install_missing_tools() {
    local missing=() tool
    for tool in "$@"; do
        command -v "$tool" >/dev/null 2>&1 || missing+=("$tool")
    done
    [[ ${#missing[@]} -eq 0 ]] && return 0

    echo -e "${YELLOW}[INFO]${NC} Fehlt: ${missing[*]} (fuer optionale Zusatzfunktionen)"
    # In einer nicht-interaktiven Shell (Cron, CI) liefert read leer zurueck
    # und faellt sauber auf "Nein" - kein apt-Aufruf ohne jemanden, der die
    # Frage tatsaechlich sieht.
    # Bei einem Update wird nicht gefragt: Dort sitzt oft niemand davor
    # (Auto-Update), und ungefragt Pakete zu installieren ist nicht Sache
    # eines Updates.
    local install_missing=""
    if [[ "${UPGRADE_MODE:-}" != "true" ]]; then
        read -p "Jetzt installieren (apt install ${missing[*]})? (y/N): " install_missing
    fi
    if [[ $install_missing =~ ^[Yy]$ ]]; then
        if apt-get install -y "${missing[@]}"; then
            echo -e "${GREEN}[OK]${NC} installiert: ${missing[*]}"
        else
            echo -e "${RED}[FAIL]${NC} Installation fehlgeschlagen - von Hand nachholen: apt install ${missing[*]}"
        fi
    else
        echo "       Spaeter von Hand: apt install ${missing[*]}"
    fi
}

preflight_checks() {
    local errors=0

    # Root check
    if [[ $EUID -ne 0 ]]; then
        echo -e "${RED}[FAIL]${NC} Must run as root"
        errors=$((errors + 1))
    fi

    # Docker running
    if ! docker info &> /dev/null; then
        echo -e "${RED}[FAIL]${NC} Docker is not running"
        errors=$((errors + 1))
    fi

    # Docker Compose
    if ! detect_compose_cmd > /dev/null 2>&1; then
        echo -e "${RED}[FAIL]${NC} Docker Compose not found (v2 recommended)"
        errors=$((errors + 1))
    fi

    # Mailcow directory
    if ! detect_mailcow_dir > /dev/null 2>&1; then
        echo -e "${RED}[FAIL]${NC} Mailcow not found (checked: ./, /opt/mailcow-dockerized, /opt/mailcow)"
        errors=$((errors + 1))
    fi

    # curl, jq, perl, sqlite3: keins davon blockiert die Kerninstallation,
    # aber ohne sie bleiben Unternehmenskontext (jq/perl) und die
    # Domain-Rang-Datenbank (sqlite3) leer. curl braucht auch ai-filter-test.sh.
    offer_install_missing_tools curl jq perl sqlite3

    return $errors
}

# Liest den API-Key aus einem bereits ausgerollten ai-mail-checker.php,
# damit ein Upgrade nicht erneut danach fragt.
extract_php_api_key() {
    local php_file="$1"
    [[ -f "$php_file" ]] || return 1
    local key
    # Erst der aktuelle Name, dann der alte. Bis einschliesslich v3.1 hiess
    # die Konstante AI_API_TOKEN; ohne diesen Rueckfall fragt ein Upgrade
    # von dort erneut nach dem Schluessel, obwohl er laengst da ist.
    key=$(grep -oP "define\('AI_API_TOKEN_DEFAULT',\s*'\K[^']*" "$php_file" 2>/dev/null | head -1)
    if [[ -z "$key" ]]; then
        key=$(grep -oP "define\('AI_API_TOKEN',\s*'\K[^']*" "$php_file" 2>/dev/null | head -1)
    fi
    if [[ -n "$key" && "$key" != "YOUR_AI_API_KEY_HERE" ]]; then
        echo "$key"
        return 0
    fi
    return 1
}

# Zaehlt die Top-Level-Services in einer Compose-Datei. Wird gebraucht, um zu
# entscheiden, ob wir eine bestehende Override-Datei gefahrlos ersetzen duerfen
# oder ob dort noch fremde Dienste stehen, die wir nicht anfassen wollen.
count_compose_services() {
    awk '/^services:[[:space:]]*$/{f=1;next} /^[^[:space:]#]/{f=0} f && /^  [a-zA-Z0-9_.-]+:[[:space:]]*$/{c++} END{print c+0}' "$1"
}

# Ist der Checker-Block in der Override-Datei noch auf dem alten Stand?
# Merkmale des aktuellen Stands: Build-Context zeigt auf data/ai-checker,
# PHP_CLI_SERVER_WORKERS ist gesetzt, der Container ist gehaertet
# (read_only) und traegt kein Datenbank-Passwort mehr.
#
# Geprueft wird nur der ai-checker-Block selbst: Ein fremder Dienst in
# derselben Datei darf MAILCOW_DBPASS haben oder kein read_only - das
# sagt ueber unseren nichts.
checker_block() {
    awk '
        /^  ai-checker:[[:space:]]*$/ { f = 1; print; next }
        f && (/^  [^[:space:]]/ || /^[^[:space:]#]/) { f = 0 }
        f { print }
    ' "$1"
}
override_is_current() {
    local block
    block=$(checker_block "$1")
    grep -q 'context:[[:space:]]*\./data/ai-checker' <<<"$block" \
        && grep -Eq 'PHP_CLI_SERVER_WORKERS=([89]|[1-9][0-9]+)' <<<"$block" \
        && grep -q 'read_only:[[:space:]]*true' <<<"$block" \
        && ! grep -q '^[[:space:]]*-[[:space:]]*MAILCOW_DBPASS' <<<"$block"
}

# Ersetzt in einer Override-Datei NUR den ai-checker-Block durch den aus
# unserer Vorlage. Alle anderen Dienste, Netzwerke und Volumes bleiben
# Zeile fuer Zeile stehen.
#
# Der Block beginnt bei "  ai-checker:" und endet vor dem naechsten
# Schluessel auf Dienst-Ebene (zwei Leerzeichen) oder auf oberster Ebene.
# Das Ergebnis wird mit "docker compose config" geprueft, bevor es die
# Datei ersetzt - schlaegt das fehl, bleibt alles beim Alten.
#   $1 = vorhandene Datei, $2 = Vorlage
merge_checker_block() {
    local current="$1" template="$2" merged
    merged=$(mktemp "$current.merge.XXXXXX") || return 1

    awk -v tpl="$template" '
        BEGIN {
            while ((getline line < tpl) > 0) {
                if (line ~ /^  ai-checker:[[:space:]]*$/) grab = 1
                else if (grab && line ~ /^[^[:space:]#]/) grab = 0
                if (grab) block = block line "\n"
            }
            close(tpl)
        }
        /^  ai-checker:[[:space:]]*$/ { printf "%s", block; skip = 1; done = 1; next }
        # Ende des alten Blocks: naechster Dienst, ein Kommentar auf
        # Dienst-Ebene (gehoert zum naechsten Dienst) oder oberste Ebene.
        skip && (/^  [^[:space:]]/ || /^[^[:space:]#]/) { skip = 0; print "" }
        !skip { print }
        END { if (!done || block == "") exit 3 }
    ' "$current" > "$merged" || { rm -f "$merged"; return 1; }

    # Gueltiges Compose? Geprueft wird im Verbund mit mailcows eigener
    # Datei, so wie docker compose sie spaeter auch liest.
    local check_cmd=""
    if docker compose version >/dev/null 2>&1; then check_cmd="docker compose"
    elif command -v docker-compose >/dev/null 2>&1; then check_cmd="docker-compose"; fi
    if [[ -n "$check_cmd" && -f docker-compose.yml ]]; then
        if ! $check_cmd -f docker-compose.yml -f "$merged" config -q >/dev/null 2>&1; then
            rm -f "$merged"
            return 2
        fi
    fi

    # Rechte und Besitzer der bisherigen Datei behalten.
    cat "$merged" > "$current"
    rm -f "$merged"
}

# === MAIN LOGIC ===

# Handle command-line arguments
case "${1:-}" in
    --check)
        echo "Running health check..."
        echo ""
        if [[ -f /usr/local/bin/ai-filter-healthcheck.sh ]]; then
            exec /usr/local/bin/ai-filter-healthcheck.sh
        else
            echo -e "${RED}Health check not installed yet. Run install.sh first.${NC}"
            exit 1
        fi
        ;;
    --upgrade)
        UPGRADE_MODE=true
        echo -e "${YELLOW}Upgrade mode${NC} - will carry your existing API key over"
        echo ""
        ;;
    --reinstall)
        UPGRADE_MODE=true
        FORCE_REPLACE=true
        echo -e "${YELLOW}Reinstall mode${NC} - every component is replaced with the shipped version."
        echo "Your API key, trusted_sender_profiles.json and the whitelist are kept; everything else"
        echo "(settings, rspamd group config, compose override) is overwritten."
        echo ""
        ;;
    --help|-h)
        echo "Usage: install.sh [OPTIONS]"
        echo ""
        echo "Options:"
        echo "  (none)      Fresh installation"
        echo "  --upgrade   Upgrade existing installation (preserves your config)"
        echo "  --reinstall Replace every component with the shipped version."
        echo "              Keeps only the API key, trusted_sender_profiles.json and the whitelist."
        echo "  --check     Run health check on existing installation"
        echo "  --help      Show this help"
        exit 0
        ;;
esac

# Preflight
echo "Preflight checks..."
if ! preflight_checks; then
    echo ""
    echo -e "${RED}Preflight checks failed. Fix the issues above and try again.${NC}"
    exit 1
fi

MAILCOW_DIR=$(detect_mailcow_dir)
COMPOSE_CMD=$(detect_compose_cmd)

echo -e "${GREEN}[OK]${NC} Mailcow found at: $MAILCOW_DIR"
echo -e "${GREEN}[OK]${NC} Docker Compose: $COMPOSE_CMD"
echo ""

cd "$MAILCOW_DIR" || exit 1

# === API KEY ===
AI_API_KEY=""

if [[ "${UPGRADE_MODE:-}" == "true" && -f "data/ai-checker/config.ini" ]]; then
    # Pre-v3 installs kept the key in config.ini
    AI_API_KEY=$(grep -oP '^token\s*=\s*\K.*' data/ai-checker/config.ini 2>/dev/null | tr -d ' ')
    [[ -n "$AI_API_KEY" ]] && echo -e "${GREEN}[OK]${NC} Using existing API key from config.ini (v2 install)"
fi

if [[ -z "$AI_API_KEY" && "${UPGRADE_MODE:-}" == "true" && -f "data/ai-checker/ai-mail-checker.php" ]]; then
    # v3 keeps the key as a PHP constant in the deployed checker script
    AI_API_KEY=$(extract_php_api_key "data/ai-checker/ai-mail-checker.php" || true)
    [[ -n "$AI_API_KEY" ]] && echo -e "${GREEN}[OK]${NC} Using existing API key from ai-mail-checker.php"
fi

if [[ -z "$AI_API_KEY" || "$AI_API_KEY" == "YOUR_API_KEY_HERE" ]]; then
    echo ""
    echo "Get your API key from: https://dcd.ionos.com/"
    echo "Navigate to: Access Management -> Tokens"
    echo ""
    read -p "Enter API key: " AI_API_KEY

    if [[ -z "$AI_API_KEY" ]]; then
        echo -e "${RED}Error: API key is required${NC}"
        exit 1
    fi

    # IONOS AI Model Hub gibt JSON Web Tokens aus - die beginnen mit "eyJ".
    # Was wie eine UUID aussieht, ist die Token-ID aus dem Token Manager,
    # nicht der Token selbst. Andere Anbieter mit OpenAI-kompatibler API
    # nutzen eigene Formate - deshalb nur ein Hinweis, kein harter Abbruch.
    if [[ $AI_API_KEY =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}- ]]; then
        echo -e "${RED}Error: That is a token ID, not the token itself.${NC}"
        echo "Copy the token value from the Token Manager - it starts with 'eyJ'."
        exit 1
    fi

    if [[ ! $AI_API_KEY =~ ^eyJ ]]; then
        echo -e "${YELLOW}Note: Key does not look like an IONOS token (JWTs start with 'eyJ')${NC}"
        read -p "Continue anyway? (y/N): " confirm
        [[ ! $confirm =~ ^[Yy]$ ]] && exit 1
    fi
fi

echo ""
echo "Installing..."
echo ""

# === DIRECTORIES ===
mkdir -p data/ai-checker
mkdir -p data/logs/ai-checker
chmod 755 data/ai-checker
# Logs enthalten pseudonymisierte Absender/Empfaenger - nicht world-readable
chmod 700 data/logs/ai-checker
# Bereits vorhandene Logdateien mitnehmen. Der Checker setzt 0600 nur beim
# Anlegen, sonst muesste er bei jedem Schreibvorgang die Rechte pruefen -
# Dateien aus einer aelteren Installation blieben dadurch world-readable.
find data/logs/ai-checker -maxdepth 1 -type f \( -name '*.log' -o -name '*.json' \) \
    -exec chmod 600 {} + 2>/dev/null || true

# === PHP SCRIPTS ===
# Der deployte Checker ist die Datei, in der am ehesten von Hand nachgebessert
# wurde - und sie traegt den API-Key. Vor dem Ueberschreiben sichern, sonst
# sind lokale Anpassungen ersatzlos weg.
if [[ -f "data/ai-checker/ai-mail-checker.php" ]]; then
    CHECKER_BACKUP="data/ai-checker/ai-mail-checker.php.backup.$(date +%s)"
    cp data/ai-checker/ai-mail-checker.php "$CHECKER_BACKUP"
    chmod 600 "$CHECKER_BACKUP"
    echo -e "${GREEN}[OK]${NC} Previous checker backed up: $CHECKER_BACKUP"
fi
cp "$SCRIPT_DIR/files/ai-checker/ai-mail-checker.php" data/ai-checker/
cp "$SCRIPT_DIR/files/ai-checker/router.php" data/ai-checker/
cp "$SCRIPT_DIR/files/ai-checker/trusted_sender_profiles.json.example" data/ai-checker/
# Uebernimmt das Sortierverhalten der Empfaenger (ai-filter-feedback.sh).
cp "$SCRIPT_DIR/files/ai-checker/feedback-import.php" data/ai-checker/
cp "$SCRIPT_DIR/files/ai-checker/feedback_exclude.txt.example" data/ai-checker/
# Zweitmeinung (ai-filter-model.sh --second): arbeitet die Warteschlange ab,
# die der Checker fuer ein zweites Modell anlegt. Ohne second-opinion.conf
# tut er nichts.
cp "$SCRIPT_DIR/files/ai-checker/second-opinion.php" data/ai-checker/
# Build-Context fuer den ai-checker-Container (bringt pdo_mysql mit,
# das im offiziellen php:8.2-cli-Image fehlt)
cp "$SCRIPT_DIR/files/ai-checker/Dockerfile" data/ai-checker/

# API key lives directly in the deployed checker script as of v3 (no more
# config.ini). Only the copy under data/ai-checker/ is touched - the
# template in this repo keeps an empty token.
AI_API_KEY_ESCAPED=$(printf '%s' "$AI_API_KEY" | sed -e 's/[\&|]/\\&/g')
sed -i "s|define('AI_API_TOKEN_DEFAULT', '')|define('AI_API_TOKEN_DEFAULT', '$AI_API_KEY_ESCAPED')|" \
    data/ai-checker/ai-mail-checker.php

chmod 644 data/ai-checker/router.php data/ai-checker/trusted_sender_profiles.json.example data/ai-checker/Dockerfile
chmod 644 data/ai-checker/feedback-import.php data/ai-checker/feedback_exclude.txt.example
chmod 644 data/ai-checker/second-opinion.php
chmod 600 data/ai-checker/ai-mail-checker.php
echo -e "${GREEN}[OK]${NC} PHP scripts installed (API key embedded in ai-mail-checker.php)"

# Leftover from a pre-v3 install - no longer read, but leave it for the
# admin to remove manually since it still contains their API key.
if [[ -f "data/ai-checker/config.ini" ]]; then
    echo -e "${YELLOW}[INFO]${NC} Found old config.ini from a previous version - it is no longer used."
    echo "       Settings now live directly in data/ai-checker/ai-mail-checker.php."
    echo "       Remove it manually once you've confirmed the new install works: rm data/ai-checker/config.ini"
fi

# === RSPAMD LUA FILTER ===
# Der Filter gehoert nach plugins.d, nicht in lua/ mit einer dofile()-Zeile in
# rspamd.local.lua. Grund steht in mailcows update.sh: dort werden vor dem
# Update nur GETRACKTE Dateien committet und anschliessend mit
# "git merge -X theirs" zusammengefuehrt - bei einem Konflikt gewinnt also
# mailcow, und eine angehaengte Loader-Zeile in der getrackten
# rspamd.local.lua ist weg. Untracked Dateien fasst update.sh dagegen nie an,
# es gibt kein "git clean". plugins.d ist ausserdem genau dafuer gedacht;
# mailcows eigenes README dort sagt: "This is where you should copy any
# rspamd custom module".
mkdir -p data/conf/rspamd/plugins.d
cp "$SCRIPT_DIR/files/rspamd/ai-content-filter.lua" data/conf/rspamd/plugins.d/
chmod 644 data/conf/rspamd/plugins.d/ai-content-filter.lua
echo -e "${GREEN}[OK]${NC} AI filter installed to plugins.d"

# Die Datei allein genuegt nicht. Rspamd findet sie dort zwar - plugins.d ist
# als try_path in der modules-Sektion eingetragen -, behandelt sie aber als
# Modul und schaltet jedes Modul ohne eigenen Konfigurationsabschnitt wieder
# ab:
#   "lua module ai-content-filter is enabled but has not been configured"
#   "ai-content-filter disabling unconfigured lua module"
# Der Abschnitt muss auf oberster Ebene stehen; local.d/<name>.conf wird fuer
# eigene Module nicht eingebunden. rspamd.conf.local ist der von mailcow
# dafuer vorgesehene Platz und enthaelt ab Werk nur einen Kommentar.
RSPAMD_CONF_LOCAL="data/conf/rspamd/rspamd.conf.local"
touch "$RSPAMD_CONF_LOCAL"
if ! grep -q 'ai-content-filter' "$RSPAMD_CONF_LOCAL"; then
    printf '\n"ai-content-filter" {\n  enabled = true;\n}\n' >> "$RSPAMD_CONF_LOCAL"
    echo -e "${GREEN}[OK]${NC} Module enabled in rspamd.conf.local"
else
    echo -e "${GREEN}[OK]${NC} Module already enabled in rspamd.conf.local"
fi

# Reste der frueheren Ablage entfernen. Liegen Datei und dofile-Zeile noch
# daneben, wird der Filter zweimal registriert - und rspamd registriert ihn
# daraufhin gar nicht. Der Healthcheck erkennt den Zustand und verweist
# hierher, also muss er hier auch behoben werden.
if [[ -f "data/conf/rspamd/lua/ai-content-filter.lua" ]]; then
    rm -f data/conf/rspamd/lua/ai-content-filter.lua
    echo -e "${GREEN}[OK]${NC} Removed the stale copy from lua/"
fi
if [[ -f "data/conf/rspamd/lua/rspamd.local.lua" ]] \
   && grep -q "ai-content-filter.lua" data/conf/rspamd/lua/rspamd.local.lua; then
    cp data/conf/rspamd/lua/rspamd.local.lua \
       "data/conf/rspamd/lua/rspamd.local.lua.backup.$(date +%s)"
    sed -i '/-- AI Content Filter loader/d; /ai-content-filter\.lua/d' \
        data/conf/rspamd/lua/rspamd.local.lua
    echo -e "${GREEN}[OK]${NC} Removed the stale dofile() line from rspamd.local.lua (backup kept)"
fi

# Die Einstellungsdatei bleibt in lua/: sie wird vom Filter explizit per
# loadfile() geladen, nicht automatisch. In plugins.d wuerde rspamd sie
# ebenfalls laden, aber in unbestimmter Reihenfolge.
if [[ ! -f "data/conf/rspamd/lua/ai-filter-settings.lua" ]]; then
    cp "$SCRIPT_DIR/files/rspamd/ai-filter-settings.lua.template" data/conf/rspamd/lua/ai-filter-settings.lua
    chmod 644 data/conf/rspamd/lua/ai-filter-settings.lua
    echo -e "${GREEN}[OK]${NC} AI filter settings created"
else
    # Diese Datei gehoert dem Betreiber, nicht der Installation: hier stehen
    # whitelist_domains, das Score-Band, log_only_mode - und http_timeout,
    # das ai-filter-model.sh --timeout mitpflegt. --reinstall hat sie frueher
    # durch die Vorlage ersetzt und damit die Timeout-Kette zerrissen.
    # Fehlende Schluessel ergaenzt das Lua-Skript zur Laufzeit selbst.
    echo -e "${GREEN}[OK]${NC} Existing ai-filter-settings.lua preserved"

    # Eine Ausnahme von "nie anfassen": skip_score_above stand per Vorgabe auf
    # 14.0, die Reject-Schwelle liegt bei 15.0. Dazwischen lag ein toter
    # Bereich - die KI wurde als "schon entschieden" uebersprungen, abgewiesen
    # wurde aber nichts, und die Mail ging mit Spam-Kopfzeile durch. Das ist
    # ein Fehler und keine Geschmacksfrage, deshalb wird er beim Upgrade
    # korrigiert. Angefasst wird ausschliesslich die alte Vorgabe; ein selbst
    # gewaehlter Wert bleibt stehen und wird nur gemeldet.
    SETTINGS_FILE="data/conf/rspamd/lua/ai-filter-settings.lua"
    CURRENT_SKIP=$(sed -n 's/^[[:space:]]*skip_score_above[[:space:]]*=[[:space:]]*\([0-9.]*\).*/\1/p' "$SETTINGS_FILE" | head -1)
    if [[ "$CURRENT_SKIP" == "14.0" || "$CURRENT_SKIP" == "14" ]]; then
        sed -i 's/^\([[:space:]]*skip_score_above[[:space:]]*=[[:space:]]*\)14\(\.0\)\?,/\115.0,/' "$SETTINGS_FILE"
        echo -e "${GREEN}[OK]${NC} skip_score_above 14.0 -> 15.0 (closed the gap below the reject threshold)"
    elif [[ -n "$CURRENT_SKIP" ]] && awk "BEGIN{exit !($CURRENT_SKIP < 15)}" 2>/dev/null; then
        echo -e "${YELLOW}[!]${NC} skip_score_above is $CURRENT_SKIP - below the reject threshold (15.0)"
        echo "    Mail scoring between the two is skipped by the AI and not rejected either."
        echo "    Raise it to 15.0 in $SETTINGS_FILE unless this is deliberate."
    fi
fi

# === ABSENDER-HISTORIE ===
# known_senders und replies beantworten lokal die Frage "kennen wir den?".
# Beide Dateien gehoeren dem Betreiber - nur anlegen, nie ueberschreiben.
for mod in known_senders replies; do
    if [[ ! -f "data/conf/rspamd/local.d/$mod.conf" ]]; then
        cp "$SCRIPT_DIR/files/rspamd/$mod.conf" "data/conf/rspamd/local.d/$mod.conf"
        chmod 644 "data/conf/rspamd/local.d/$mod.conf"
        echo -e "${GREEN}[OK]${NC} $mod enabled (sender history)"
    else
        echo -e "${GREEN}[OK]${NC} Existing $mod.conf preserved"
    fi
done

# === WEGWERF-TLDS ===
# Punktaufschlag fuer Absenderdomains auf haeufig missbrauchten Endungen.
# Die Pruefung selbst steckt seit 11.10. im Lua-Modul (AI_FILTER_FISHY_TLD),
# die Liste liegt in custom/ - nur dieser Unterordner ist im Container als
# /etc/rspamd/custom eingehaengt. Vorher lag sie im Wurzelordner
# data/conf/rspamd/, den mailcow gar nicht einhaengt: Rspamd meldete
# "map file is not found", der Aufschlag hat nie gegriffen.
# Die Map gehoert dem Betreiber und wird nie ueberschrieben; eine alte
# Fassung im Wurzelordner zieht mitsamt eigenen Ergaenzungen um.
mkdir -p data/conf/rspamd/custom
TLD_MAP="data/conf/rspamd/custom/ai-filter-tlds.map"
if [[ ! -f "$TLD_MAP" ]]; then
    if [[ -f "data/conf/rspamd/ai-filter-tlds.map" ]]; then
        mv "data/conf/rspamd/ai-filter-tlds.map" "$TLD_MAP"
        echo -e "${GREEN}[OK]${NC} Fishy-TLD list moved to custom/ (it was never visible to Rspamd before)"
    else
        cp "$SCRIPT_DIR/files/rspamd/ai-filter-tlds.map" "$TLD_MAP"
        echo -e "${GREEN}[OK]${NC} Fishy-TLD list installed"
    fi
    chmod 644 "$TLD_MAP"
else
    echo -e "${GREEN}[OK]${NC} Existing custom/ai-filter-tlds.map preserved"
    if [[ -f "data/conf/rspamd/ai-filter-tlds.map" ]]; then
        echo -e "${YELLOW}[!]${NC} data/conf/rspamd/ai-filter-tlds.map is no longer read - custom/ai-filter-tlds.map is."
        echo    "    Move any own additions over, then delete the old file."
    fi
fi

# Die alte Multimap-Regel wieder aus mailcows local.d/multimap.conf holen.
# Die Datei gehoert zu mailcows Repository: update.sh schleppt jede
# Aenderung als lokalen Commit mit, und aendert upstream dieselbe Datei,
# bricht das Update (auch der woechentliche Autoupdate) mit einem
# Merge-Konflikt ab. Ausserdem wuerde Rspamd das Symbol sonst doppelt
# registrieren - einmal hier, einmal im Lua-Modul.
# Entfernt wird genau der Block, den fruehere Fassungen angehaengt haben:
# sein Kopfkommentar und der Abschnitt AI_FILTER_FISHY_TLD { ... }.
MULTIMAP="data/conf/rspamd/local.d/multimap.conf"
if grep -qs "AI_FILTER_FISHY_TLD" "$MULTIMAP"; then
    cp "$MULTIMAP" "$MULTIMAP.backup.$(date +%s)"
    awk '
        state == 0 && /^# Punktaufschlag fuer Absender auf Wegwerf-Topleveldomains/ { state = 1; next }
        state == 1 && (/^#/ || /^[[:space:]]*$/) { next }
        state == 1 && /^AI_FILTER_FISHY_TLD[[:space:]]*\{/ { state = 2; next }
        state == 1 { state = 0 }
        state == 0 && /^AI_FILTER_FISHY_TLD[[:space:]]*\{/ { state = 2; next }
        state == 2 { if (/^}/) state = 0; next }
        { print }
    ' "$MULTIMAP" > "$MULTIMAP.tmp" && cat "$MULTIMAP.tmp" > "$MULTIMAP"
    rm -f "$MULTIMAP.tmp"
    if grep -qs "AI_FILTER_FISHY_TLD" "$MULTIMAP"; then
        echo -e "${YELLOW}[!]${NC} Could not remove the old AI_FILTER_FISHY_TLD rule from $MULTIMAP - please delete it by hand"
    else
        echo -e "${GREEN}[OK]${NC} Old fishy-TLD rule removed from mailcow's multimap.conf (backup kept)"
    fi
fi
echo -e "${GREEN}[OK]${NC} Fishy-TLD scoring active in the Lua module (+2.5, never blocks alone)"

# === WHITELIST ===
# Gehoert dem Betreiber, wird nie ueberschrieben - auch nicht von
# --reinstall. Gepflegt wird sie mit ai-filter-whitelist.sh. Liegt in
# lua/ neben den Einstellungen, weil genau dieses Verzeichnis sicher im
# Rspamd-Container eingehaengt ist.
if [[ ! -f "data/conf/rspamd/lua/ai-filter-whitelist.map" ]]; then
    cp "$SCRIPT_DIR/files/rspamd/ai-filter-whitelist.map" data/conf/rspamd/lua/ai-filter-whitelist.map
    chmod 644 data/conf/rspamd/lua/ai-filter-whitelist.map
    echo -e "${GREEN}[OK]${NC} Whitelist created (empty) - manage with ai-filter-whitelist.sh"
else
    WL_COUNT=$(sed -e 's/#.*$//' data/conf/rspamd/lua/ai-filter-whitelist.map | grep -c '[^[:space:]]' || true)
    echo -e "${GREEN}[OK]${NC} Existing whitelist preserved ($WL_COUNT entries)"
fi


# === GREYLISTING ===
# Kostet Erstkontakten ein paar Minuten und raeumt billige Massenversender
# ab. Nur anlegen, nie ueberschreiben - wer es abstellt, soll das behalten.
if [[ ! -f "data/conf/rspamd/local.d/greylisting.conf" ]]; then
    cp "$SCRIPT_DIR/files/rspamd/greylisting.conf" data/conf/rspamd/local.d/greylisting.conf
    chmod 644 data/conf/rspamd/local.d/greylisting.conf
    echo -e "${GREEN}[OK]${NC} Greylisting enabled (first contact delayed ~5 min)"
else
    echo -e "${GREEN}[OK]${NC} Existing greylisting.conf preserved"
fi

# === RSPAMD GROUPS ===
if [[ -f "data/conf/rspamd/local.d/groups.conf" ]]; then
    if ! grep -q 'group "ai_filter"' data/conf/rspamd/local.d/groups.conf; then
        cat "$SCRIPT_DIR/files/rspamd/groups.conf.append" >> data/conf/rspamd/local.d/groups.conf
        echo -e "${GREEN}[OK]${NC} Groups config updated"
    elif [[ "${FORCE_REPLACE:-}" == "true" ]]; then
        # Nur den ai_filter-Block herausschneiden und frisch anhaengen -
        # andere Gruppen in der Datei bleiben unberuehrt.
        cp data/conf/rspamd/local.d/groups.conf \
           "data/conf/rspamd/local.d/groups.conf.backup.$(date +%s)"
        sed -i '/group "ai_filter"/,/^}/d' data/conf/rspamd/local.d/groups.conf
        cat "$SCRIPT_DIR/files/rspamd/groups.conf.append" >> data/conf/rspamd/local.d/groups.conf
        echo -e "${GREEN}[OK]${NC} Groups config replaced (backup kept)"
    else
        echo -e "${GREEN}[OK]${NC} Groups config already present"
    fi
else
    cp "$SCRIPT_DIR/files/rspamd/groups.conf.append" data/conf/rspamd/local.d/groups.conf
    echo -e "${GREEN}[OK]${NC} Groups config created"
fi

# === DOCKER COMPOSE OVERRIDE ===
if [[ -f "docker-compose.override.yml" ]]; then
    if grep -q "ai-checker" docker-compose.override.yml; then
        if override_is_current docker-compose.override.yml; then
            echo -e "${GREEN}[OK]${NC} docker-compose.override.yml is up to date"
        else
            # Der Installer hat diese Datei frueher nie aktualisiert. Dadurch
            # blieben Installationen auf einem Override haengen, der pdo_mysql
            # nicht mitbringt - die Interne-Mail-Erkennung war dann dauerhaft
            # kaputt, ohne dass es irgendwo aufgefallen waere.
            echo -e "${YELLOW}[INFO]${NC} docker-compose.override.yml is outdated:"
            CHECKER_BLOCK=$(checker_block docker-compose.override.yml)
            grep -q 'context:[[:space:]]*\./data/ai-checker' <<<"$CHECKER_BLOCK" \
                || echo "         - build context does not point at data/ai-checker (pdo_mysql missing)"
            grep -Eq 'PHP_CLI_SERVER_WORKERS=([89]|[1-9][0-9]+)' <<<"$CHECKER_BLOCK" \
                || echo "         - fewer than 8 request workers (a stalled provider blocks them all)"
            grep -q '^[[:space:]]*-[[:space:]]*MAILCOW_DBPASS' <<<"$CHECKER_BLOCK" \
                && echo "         - the container still carries the mailcow database password (no longer needed)"
            grep -q 'read_only:[[:space:]]*true' <<<"$CHECKER_BLOCK" \
                || echo "         - container hardening missing (read-only filesystem, no capabilities)"

            OVERRIDE_SERVICES=$(count_compose_services docker-compose.override.yml)

            if [[ "$OVERRIDE_SERVICES" -le 1 ]]; then
                OVERRIDE_BACKUP="docker-compose.override.yml.backup.$(date +%s)"
                cp docker-compose.override.yml "$OVERRIDE_BACKUP"
                echo "       ai-checker is the only service in the file, so it can be"
                echo "       replaced safely. Backup: $OVERRIDE_BACKUP"
                if [[ "${FORCE_REPLACE:-}" == "true" || "${UPGRADE_MODE:-}" == "true" ]]; then
                    upd="y"
                else
                    read -p "Update docker-compose.override.yml? (Y/n): " upd
                fi
                if [[ ! $upd =~ ^[Nn]$ ]]; then
                    cp "$SCRIPT_DIR/files/docker-compose.override.yml" docker-compose.override.yml
                    echo -e "${GREEN}[OK]${NC} docker-compose.override.yml updated (backup kept)"
                else
                    echo -e "${YELLOW}[WARN]${NC} Keeping the old file - the points listed above stay as they are."
                fi
            else
                # Fremde Dienste in der Datei: Die bleiben unangetastet,
                # ersetzt wird ausschliesslich der ai-checker-Block.
                OVERRIDE_BACKUP="docker-compose.override.yml.backup.$(date +%s)"
                cp -p docker-compose.override.yml "$OVERRIDE_BACKUP"
                echo "       The file defines $OVERRIDE_SERVICES services. Only the ai-checker block"
                echo "       will be replaced; everything else stays as it is."
                echo "       Backup: $OVERRIDE_BACKUP"
                if [[ "${FORCE_REPLACE:-}" == "true" || "${UPGRADE_MODE:-}" == "true" ]]; then
                    upd="y"
                else
                    read -p "Replace the ai-checker block? (Y/n): " upd
                fi
                if [[ ! $upd =~ ^[Nn]$ ]]; then
                    if merge_checker_block docker-compose.override.yml "$SCRIPT_DIR/files/docker-compose.override.yml" \
                        && override_is_current docker-compose.override.yml; then
                        echo -e "${GREEN}[OK]${NC} ai-checker block updated, other services untouched (backup kept)"
                    else
                        cp -p "$OVERRIDE_BACKUP" docker-compose.override.yml
                        echo -e "${YELLOW}[WARN]${NC} Could not update the block safely - the file is unchanged."
                        echo "       Merge the ai-checker block by hand from:"
                        echo "         $SCRIPT_DIR/files/docker-compose.override.yml"
                    fi
                else
                    echo -e "${YELLOW}[WARN]${NC} Keeping the old file - the points listed above stay as they are."
                fi
            fi
        fi
    else
        echo -e "${YELLOW}[INFO]${NC} docker-compose.override.yml exists but has no ai-checker service"
        cp docker-compose.override.yml "docker-compose.override.yml.backup.$(date +%s)"
        echo ""
        echo "Your existing override file has been backed up."
        echo "You need to manually add the ai-checker service."
        echo "Reference: $SCRIPT_DIR/files/docker-compose.override.yml"
        echo ""
        read -p "Replace with our template? (y/N): " replace
        if [[ $replace =~ ^[Yy]$ ]]; then
            cp "$SCRIPT_DIR/files/docker-compose.override.yml" docker-compose.override.yml
            echo -e "${GREEN}[OK]${NC} docker-compose.override.yml replaced (backup saved)"
        fi
    fi
else
    cp "$SCRIPT_DIR/files/docker-compose.override.yml" docker-compose.override.yml
    echo -e "${GREEN}[OK]${NC} docker-compose.override.yml installed"
fi

# === SYSTEM SCRIPTS ===
cp "$SCRIPT_DIR"/files/scripts/ai-filter-*.sh /usr/local/bin/
chmod +x /usr/local/bin/ai-filter-*.sh

cp "$SCRIPT_DIR/files/scripts/logrotate-ai-filter" /etc/logrotate.d/ai-filter
echo -e "${GREEN}[OK]${NC} Management scripts installed"

# === ZWEIFELSFALL-REPORT ===
# Ein taeglicher Cron, der nur dann eine Mail schickt, wenn sich der Filter
# selbst widerspricht. Gibt es nichts zu melden, bleibt es still - deshalb
# ist der Eintrag auch dann harmlos, wenn keine Adresse gesetzt ist.
cat > /etc/cron.d/ai-filter-report <<'CRON'
# Zweifelsfaelle des AI-Spamfilters, werktags um 8 Uhr.
# Adresse setzen mit: ai-filter-report.sh --set-to du@example.com
# Abstellen mit:      ai-filter-report.sh --disable
0 8 * * 1-5 root /usr/local/bin/ai-filter-report.sh --mail >/dev/null 2>&1
CRON
chmod 644 /etc/cron.d/ai-filter-report
echo -e "${GREEN}[OK]${NC} Daily report scheduled (weekdays 08:00)"

# === MARKEN-DOMAINS ===
# Woechentlich aus der Majestic Million erzeugt. Die Datei bleibt auf
# diesem Server und wird bewusst NICHT mit dem Projekt ausgeliefert: Die
# Quelle steht unter CC BY 3.0, und wer nichts weitergibt, muss auch
# nichts nennen.
# Container-Image aktuell halten: PHP 8.x samt Patches und Debian-Updates.
# Sonntags 3:30, vor der Markenliste. Bei einem kaputten Build laeuft der
# alte Container weiter, ein kranker neuer wird zurueckgedreht - beides
# meldet das Skript per Mail an die Report-Adresse.
cat > /etc/cron.d/ai-filter-image <<'CRON'
# ai-checker-Image neu bauen (frisches php:8-cli), sonntags um 3:30.
# Von Hand: ai-filter-update-image.sh    Stand: ai-filter-update-image.sh --status
30 3 * * 0 root /usr/local/bin/ai-filter-update-image.sh --cron >/dev/null 2>&1
CRON
chmod 644 /etc/cron.d/ai-filter-image

# Eigene Domains fuer den Checker exportieren. Er fragt die mailcow-
# Datenbank nicht mehr selbst ab und traegt deren Passwort nicht mehr.
# Einmal sofort (der Container wird weiter unten neu gestartet und soll
# die Liste dann vorfinden), danach stuendlich.
cat > /etc/cron.d/ai-filter-domains <<'CRON'
# Eigene mailcow-Domains fuer den ai-checker, stuendlich.
# Von Hand: ai-filter-domains.sh          Stand: ai-filter-domains.sh --status
7 * * * * root /usr/local/bin/ai-filter-domains.sh >/dev/null 2>&1
CRON
chmod 644 /etc/cron.d/ai-filter-domains
if ! /usr/local/bin/ai-filter-domains.sh; then
    echo -e "${YELLOW}[WARN]${NC} Domainliste konnte nicht exportiert werden. Der Checker nutzt solange"
    echo "       seine zuletzt bekannte Liste; der stuendliche Lauf holt es nach."
    echo "       Von Hand: ai-filter-domains.sh"
fi

# Hinweis auf neuere Fassungen. Bewusst KEIN automatisches Update: Das
# wuerde jedem, der ins Repository schreiben kann, nachts root auf diesem
# Server geben. ai-filter-version.sh sieht nur nach und schickt montags
# eine Mail an die Report-Adresse, solange der Server zurueckliegt.
#
# Hier wird vermerkt, welcher Stand gerade installiert wird - verglichen
# wird spaeter damit, nicht mit dem Repository-Ordner. Wer "git pull"
# macht und install.sh vergisst, liegt ebenfalls zurueck.
UPDATE_CONF="data/ai-checker/update.conf"
if [[ -d "$SCRIPT_DIR/.git" ]] && command -v git >/dev/null 2>&1; then
    INSTALLED_COMMIT=$(git -c safe.directory="$SCRIPT_DIR" -C "$SCRIPT_DIR" rev-parse HEAD 2>/dev/null || true)
    ( umask 077; touch "$UPDATE_CONF" )
    set_update_conf() {
        if grep -q "^[[:space:]]*$1[[:space:]]*=" "$UPDATE_CONF"; then
            sed -i "s|^[[:space:]]*$1[[:space:]]*=.*|$1 = $2|" "$UPDATE_CONF"
        else
            printf '%s = %s\n' "$1" "$2" >> "$UPDATE_CONF"
        fi
    }
    set_update_conf repo "$SCRIPT_DIR"
    [[ -n "$INSTALLED_COMMIT" ]] && set_update_conf installed "$INSTALLED_COMMIT"
    grep -q '^[[:space:]]*branch[[:space:]]*=' "$UPDATE_CONF" || set_update_conf branch main
    cat > /etc/cron.d/ai-filter-version <<'CRON'
# Hinweis auf eine neuere Fassung des AI-Spamfilters, montags um 7:30.
# Installiert wird nichts. Stand: ai-filter-version.sh   Abstellen: ai-filter-version.sh --disable
30 7 * * 1 root /usr/local/bin/ai-filter-version.sh --mail >/dev/null 2>&1
CRON
    chmod 644 /etc/cron.d/ai-filter-version
    echo -e "${GREEN}[OK]${NC} Weekly notice about newer versions scheduled (Mondays 07:30, nothing is installed automatically)"
else
    echo -e "${YELLOW}[INFO]${NC} No git checkout at $SCRIPT_DIR - no notice about newer versions"
fi

# Sortierverhalten der Empfaenger auswerten: Was aus dem Junk zurueckgeholt
# oder von Hand hineingeschoben wurde, ist die einzige belastbare Antwort
# auf "erwuenscht oder nicht". Liest nur Kopfzeilen, nachts um 2:17.
# Der Checker wertet das seit 12.11. standardmaessig aus (RELATIONSHIP_MODE).
cat > /etc/cron.d/ai-filter-feedback <<'CRON'
# Sortierverhalten der Empfaenger (nur Kopfzeilen), taeglich um 2:17.
# Von Hand: ai-filter-feedback.sh --dry-run    Stand: ai-filter-feedback.sh --status
17 2 * * * root /usr/local/bin/ai-filter-feedback.sh >/dev/null 2>&1
CRON
chmod 644 /etc/cron.d/ai-filter-feedback

cat > /etc/cron.d/ai-filter-brands <<'CRON'
# Marken-Domains fuer die Impersonation-Erkennung, sonntags um 4 Uhr.
# Von Hand: ai-filter-brands.sh          Stand: ai-filter-brands.sh --status
0 4 * * 0 root /usr/local/bin/ai-filter-brands.sh >/dev/null 2>&1
CRON
chmod 644 /etc/cron.d/ai-filter-brands

BRAND_COUNT=0
if [[ -f "data/ai-checker/brand_domains.txt" ]]; then
    BRAND_COUNT=$(grep -vc '^#' data/ai-checker/brand_domains.txt || echo 0)
fi

# Eine vorhandene Liste bleibt stehen - ausser sie ist unplausibel klein.
# Aus den ersten 10000 Domains muessen einige tausend Marken werden; kommt
# deutlich weniger heraus, stammt die Datei aus einem abgebrochenen Lauf
# und wuerde hier stillschweigend konserviert. Genau das waere am 31.08.
# auf einem der beiden Server passiert, wo ein Fehler im Generator nur 54
# Eintraege hinterlassen hatte.
if [[ "$BRAND_COUNT" -ge 1000 ]]; then
    echo -e "${GREEN}[OK]${NC} Existing brand list preserved ($BRAND_COUNT brands)"
else
    if [[ "$BRAND_COUNT" -gt 0 ]]; then
        echo -e "${YELLOW}[INFO]${NC} Brand list has only $BRAND_COUNT entries - rebuilding"
    else
        echo "Erzeuge die Markenliste (einmaliger Download, ca. 80 MB) ..."
    fi
    if /usr/local/bin/ai-filter-brands.sh; then
        :
    else
        echo -e "${YELLOW}[INFO]${NC} Markenliste konnte nicht erzeugt werden."
        echo "       Der Filter laeuft ohne sie weiter, nur mit der kleinen"
        echo "       eingebauten Markenliste. Spaeter nachholen:"
        echo "         ai-filter-brands.sh --debug"
    fi
fi

# === UNTERNEHMENSKONTEXT ===
# Was macht der Empfaenger eigentlich? Ohne diese Angabe beurteilt das
# Modell jede Mail ohne zu wissen, an wen sie geht - und eine Zimmeranfrage
# an eine Softwarefirma sieht dann aus wie normale Geschaeftspost.
# Woechentlich, damit neu angelegte Mailcow-Domains dazukommen; bestehende
# Eintraege werden dabei nicht angefasst.
cat > /etc/cron.d/ai-filter-context <<'CRON'
# Unternehmenskontext der eigenen Domains, sonntags um 5 Uhr.
# Nur neue Domains. Alles neu bestimmen: ai-filter-context.sh --refresh
0 5 * * 0 root /usr/local/bin/ai-filter-context.sh >/dev/null 2>&1
CRON
chmod 644 /etc/cron.d/ai-filter-context

if [[ -f "data/ai-checker/business_context.json" ]] \
   && grep -q '"art"' data/ai-checker/business_context.json 2>/dev/null; then
    echo -e "${GREEN}[OK]${NC} Unternehmenskontext bereits hinterlegt (bleibt unveraendert)"
else
    echo ""
    echo "Bestimme, was die eigenen Domains beruflich tun (je ein Website-Abruf"
    echo "und eine kurze KI-Anfrage) ..."
    if /usr/local/bin/ai-filter-context.sh; then
        :
    else
        echo -e "${YELLOW}[INFO]${NC} Unternehmenskontext konnte nicht bestimmt werden."
        echo "       Der Filter laeuft ohne ihn weiter wie bisher. Spaeter nachholen:"
        echo "         ai-filter-context.sh"
    fi
fi

# === DOMAIN-RANG-DATENBANK ===
# Wie etabliert ist eine Absenderdomain (Majestic Million, volle 1-Mio.-
# Liste)? Braucht sqlite3 zum Erzeugen und pdo_sqlite im Checker-Container
# (siehe Dockerfile) zum Abfragen. sqlite3 wurde schon bei den Preflight-
# Checks ganz am Anfang angeboten - hier nur noch der Stand.
if ! command -v sqlite3 >/dev/null 2>&1; then
    echo -e "${YELLOW}[INFO]${NC} Ohne sqlite3 bleibt die Domain-Rang-Datenbank aus - Filter laeuft normal weiter."
else
    cat > /etc/cron.d/ai-filter-rank <<'CRON'
# Domain-Rang-Datenbank (Majestic Million, volle Liste), sonntags um 6 Uhr.
# Von Hand: ai-filter-rank.sh          Stand: ai-filter-rank.sh --status
0 6 * * 0 root /usr/local/bin/ai-filter-rank.sh >/dev/null 2>&1
CRON
    chmod 644 /etc/cron.d/ai-filter-rank

    RANK_ROWS=0
    if [[ -f "data/ai-checker/domain_ranks.sqlite" ]]; then
        RANK_ROWS=$(sqlite3 "data/ai-checker/domain_ranks.sqlite" 'SELECT COUNT(*) FROM ranks' 2>/dev/null || echo 0)
    fi

    # Wie bei der Markenliste: eine kaputte/abgebrochene Datei nicht auf
    # ewig stillschweigend behalten. Die volle Liste hat ~1 Mio. Zeilen.
    if [[ "$RANK_ROWS" -ge 500000 ]]; then
        echo -e "${GREEN}[OK]${NC} Domain-Rang-Datenbank vorhanden ($RANK_ROWS Domains, bleibt unveraendert)"
    else
        if [[ "$RANK_ROWS" -gt 0 ]]; then
            echo -e "${YELLOW}[INFO]${NC} Domain-Rang-Datenbank hat nur $RANK_ROWS Zeilen - wird neu erzeugt"
        else
            echo "Erzeuge die Domain-Rang-Datenbank (einmaliger Download, ca. 80 MB) ..."
        fi
        if /usr/local/bin/ai-filter-rank.sh; then
            :
        else
            echo -e "${YELLOW}[INFO]${NC} Domain-Rang-Datenbank konnte nicht erzeugt werden."
            echo "       Der Filter laeuft ohne sie weiter. Spaeter nachholen:"
            echo "         ai-filter-rank.sh"
        fi
    fi
fi

if [[ "${UPGRADE_MODE:-}" != "true" \
      && -z "$(sed -n 's/^[[:space:]]*report_to[[:space:]]*=[[:space:]]*//p' data/ai-checker/report.conf 2>/dev/null | head -1)" ]]; then
    echo ""
    echo "The report mails you the cases where the filter contradicts itself."
    echo "Leave empty to skip - you can set it later with --set-to."
    read -p "Report recipient address: " REPORT_ADDR
    if [[ -n "$REPORT_ADDR" && "$REPORT_ADDR" == *@* ]]; then
        /usr/local/bin/ai-filter-report.sh --set-to "$REPORT_ADDR" >/dev/null \
            && echo -e "${GREEN}[OK]${NC} Report goes to $REPORT_ADDR"
    else
        echo -e "${YELLOW}[INFO]${NC} No address set - the report only prints on the terminal"
    fi
fi

# === START CONTAINERS ===
echo ""
echo "The ai-checker container needs to be built/started, and Rspamd needs a"
echo "restart to actually load the filter - 'up -d' alone leaves a running"
echo "Rspamd untouched, so the filter would stay inactive."
# Bei einem Update wird nicht gefragt: Ein Update, nach dem der alte Stand
# weiterlaeuft, ist keins - und das Auto-Update hat niemanden, der antwortet.
if [[ "${UPGRADE_MODE:-}" == "true" ]]; then
    start_containers="y"
    echo "Update: starting ai-checker and restarting Rspamd."
else
    read -p "Start ai-checker and restart Rspamd now? (y/N): " start_containers
fi

if [[ $start_containers =~ ^[Yy]$ ]]; then
    # --pull: immer mit frischem Basis-Image bauen. Ohne das nimmt Docker
    # das Image aus dem Cache, und PHP-Patches wie Debian-Sicherheitsupdates
    # kommen nie an - der Container blieb auf dem Stand des ersten Installs.
    $COMPOSE_CMD build --pull ai-checker && $COMPOSE_CMD up -d ai-checker
    sleep 5

    if $COMPOSE_CMD ps 2>/dev/null | grep -q "ai-checker.*Up\|ai-checker.*running"; then
        echo -e "${GREEN}[OK]${NC} ai-checker container running"
    else
        echo -e "${RED}[FAIL]${NC} ai-checker container failed to start"
        echo "       Check: $COMPOSE_CMD logs ai-checker"
    fi

    # Ohne diesen Restart laedt Rspamd ai-content-filter.lua nicht und der
    # Filter bleibt stumm - das ist der haeufigste "es passiert nichts"-Fall.
    echo "Restarting Rspamd to load the filter..."
    $COMPOSE_CMD restart rspamd-mailcow
    # Rspamd braucht ein paar Sekunden, bis die Lua-Dateien geladen sind, und
    # loggt beim Start sehr viel - mit einem kurzen sleep und einem kleinen
    # tail-Fenster ist die Init-Zeile leicht zu verpassen. Also nachfassen.
    FILTER_LOADED=false
    for _ in $(seq 1 10); do
        if $COMPOSE_CMD logs --tail=2000 rspamd-mailcow 2>/dev/null \
             | grep -q "AI Content Filter initialized"; then
            FILTER_LOADED=true
            break
        fi
        sleep 3
    done

    if [[ "$FILTER_LOADED" == "true" ]]; then
        echo -e "${GREEN}[OK]${NC} AI filter loaded in Rspamd"
    else
        echo -e "${YELLOW}[WARN]${NC} Could not confirm the filter loaded after 30s"
        echo "       Check: $COMPOSE_CMD logs rspamd-mailcow | grep 'AI Filter'"
    fi
else
    echo -e "${YELLOW}[INFO]${NC} Nothing started. The filter stays INACTIVE until you run:"
    echo "         $COMPOSE_CMD build --pull ai-checker && $COMPOSE_CMD up -d ai-checker"
    echo "         $COMPOSE_CMD restart rspamd-mailcow"
fi

echo ""
echo "================================================"
echo -e "  ${GREEN}Installation Complete!${NC}"
echo "================================================"
echo ""
echo "Configuration: $MAILCOW_DIR/data/ai-checker/ai-mail-checker.php"
echo "  (edit the constants near the top of the file - budget, model, score caps, etc.)"
echo "Custom trusted senders: $MAILCOW_DIR/data/ai-checker/trusted_sender_profiles.json"
echo "  (copy from trusted_sender_profiles.json.example in the same directory)"
echo ""
echo "Commands:"
echo "  ai-filter-log.sh       Recent verdicts (-h for filters)"
echo "  ai-filter-stats.sh     Summary"
echo "  ai-filter-test.sh      End-to-end check"
echo "  ai-filter-healthcheck.sh  Health check (also: install.sh --check)"
echo "  ai-filter-model.sh     Show or change the model / AI provider; --second for a second opinion"
echo "  ai-filter-compare.sh   Compare the active model with the second opinion"
echo "  ai-filter-report.sh    Cases where the filter contradicts itself"
echo "  ai-filter-context.sh   Recipient context; --hint sets what only you know"
echo "  ai-filter-whitelist.sh Senders that are always delivered unless the account is abused"
echo "  ai-filter-version.sh   Is a newer version available? (weekly mail; installs nothing)"
echo "  ai-filter-domains.sh   Export local domains for the checker (hourly via cron)"
echo "  ai-filter-feedback.sh  What recipients rescued from / moved to Junk (nightly; --status, --dry-run)"
echo "  ai-filter-update-image.sh  Rebuild the ai-checker image (weekly via cron, with rollback)"
echo ""
echo "Logs: $COMPOSE_CMD logs -f ai-checker"
echo ""
echo "Tip: Set log_only_mode = true in ai-filter-settings.lua to test"
echo "     without affecting mail delivery!"
echo ""
