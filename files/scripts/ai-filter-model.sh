#!/bin/bash
# Shows and changes which AI model and provider the filter talks to.
#
# The deployed ai-mail-checker.php ships with IONOS as its default. A profile
# in data/ai-checker/provider.conf overrides that without touching the script,
# so an install.sh --reinstall cannot silently reset the choice.

set -uo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; DIM='\033[2m'; NC='\033[0m'

usage() {
    cat <<'USAGE'
Usage: ai-filter-model.sh [OPTION]

  (no option)        show the active provider, model and token state
  --models           list the models the active provider offers
  --model ID         switch to another model of the same provider
  --use PROVIDER     switch provider: ionos | hetzner
                     (combine with --model ID to pick the model in one go)
  --second PROVIDER  let a second model judge the same mails, for comparison
                     only - delivery stays with the active provider.
                     Combine with --model ID; see ai-filter-compare.sh
  --second off       stop the second opinion
  --token            replace the API token of the active provider (asks for
                     it, tests it first, writes nothing if the test fails)
  --second-token     the same for the second opinion
  --cost EUR         cost per API call, feeds the monthly budget guard
  --reasoning LEVEL  low | medium | high - trades answer time for thinking
  --timeout SEC      how long the API may take - also adjusts rspamd's
                     http_timeout and task_timeout so the chain stays sane
  --test             send one request with the current settings, change nothing
  --reset            drop the profile, back to the shipped defaults
  -h, --help         this text

Every change is verified against the live API first. If the test request
fails, nothing is written - the filter keeps running on what it had.

MAILCOW_DIR can be set to point at a mailcow installation elsewhere.
USAGE
}

# --- Anbieter-Vorgaben -------------------------------------------------
# cost_per_call speist die Budgetbremse im Checker und haengt am Modell.
preset_endpoint() {
    case "$1" in
        ionos)   echo "https://openai.inference.de-txl.ionos.com/v1/chat/completions" ;;
        hetzner) echo "https://inference.hetzner.com/v1/chat/completions" ;;
        *) return 1 ;;
    esac
}
# Weitere Adressen, unter denen ein Anbieter schon erreichbar war. Hetzner
# hat waehrend des Experiments /api/v1 verwendet, seit dem bezahlten
# Angebot (01.12.2026) /v1. Gewaehlt wird die erste, die antwortet.
preset_endpoint_alternatives() {
    case "$1" in
        hetzner) echo "https://inference.hetzner.com/api/v1/chat/completions" ;;
    esac
}
preset_model() {
    case "$1" in
        ionos)   echo "openai/gpt-oss-120b" ;;
        hetzner) echo "zai-org/GLM-5.3-Flash" ;;
        *) return 1 ;;
    esac
}
preset_cost() {
    case "$1" in
        ionos)   echo "0.00034" ;;
        # GLM 5.3 Flash: 0,10 EUR je Mio. Token Eingabe, 0,40 EUR Ausgabe
        # (Reasoning zaehlt als Ausgabe). Bei rund 4000 Token Prompt und
        # 600 Token Antwort ~0,0006 EUR je Mail. Fuer GLM 5.3 (ohne Flash)
        # eher 0,004 - dann mit --cost nachziehen.
        hetzner) echo "0.0006" ;;
        *) return 1 ;;
    esac
}

ACTION=status
ARG=""
MODEL_ARG=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --models)  ACTION=models; shift ;;
        # --model allein wechselt das Modell; zusammen mit --use oder
        # --second waehlt es das Modell beim neuen Anbieter, egal in
        # welcher Reihenfolge die beiden stehen.
        --model)   MODEL_ARG="${2:-}"; [[ $ACTION == status ]] && ACTION=setmodel; shift 2 ;;
        --use)     ACTION=useprovider; ARG="${2:-}"; shift 2 ;;
        --second)  ACTION=second; ARG="${2:-}"; shift 2 ;;
        --token)   ACTION=settoken; shift ;;
        --second-token) ACTION=secondtoken; shift ;;
        --cost)    ACTION=setcost; ARG="${2:-}"; shift 2 ;;
        --reasoning) ACTION=setreasoning; ARG="${2:-}"; shift 2 ;;
        --timeout) ACTION=settimeout; ARG="${2:-}"; shift 2 ;;
        --test)    ACTION=test; shift ;;
        --reset)   ACTION=reset; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Unknown option: $1"; echo; usage; exit 1 ;;
    esac
done
[[ $ACTION == setmodel ]] && ARG="$MODEL_ARG"

command -v curl >/dev/null || { echo -e "${RED}curl is required${NC}"; exit 1; }
command -v jq   >/dev/null || { echo -e "${RED}jq is required${NC} - apt install jq"; exit 1; }

if [[ -z "${MAILCOW_DIR:-}" ]]; then
    for dir in /opt/mailcow-dockerized /opt/mailcow; do
        [[ -f "$dir/mailcow.conf" ]] && MAILCOW_DIR="$dir" && break
    done
fi
[[ -n "${MAILCOW_DIR:-}" ]] || { echo -e "${RED}Mailcow directory not found${NC}"; exit 1; }
cd "$MAILCOW_DIR" || exit 1

CHECKER="data/ai-checker/ai-mail-checker.php"
CONF="data/ai-checker/provider.conf"
SECOND_CONF="data/ai-checker/second-opinion.conf"
SECOND_CRON="/etc/cron.d/ai-filter-second"
PROFILE_DIR="data/ai-checker/profiles"
LUA_SETTINGS="data/conf/rspamd/lua/ai-filter-settings.lua"
RSPAMD_OPTIONS="data/conf/rspamd/local.d/options.inc"

[[ -f "$CHECKER" ]] || { echo -e "${RED}Checker not installed:${NC} $MAILCOW_DIR/$CHECKER"; exit 1; }

if docker compose version >/dev/null 2>&1; then COMPOSE_CMD="docker compose"
elif command -v docker-compose >/dev/null 2>&1; then COMPOSE_CMD="docker-compose"
else echo -e "${RED}Docker Compose not found${NC}"; exit 1; fi

# --- Auslesen ----------------------------------------------------------
# Reihenfolge wie im Checker: Profil schlaegt Auslieferungszustand.
conf_value() {
    [[ -f "$CONF" ]] || return 1
    sed -n "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*//p" "$CONF" | head -1
}
php_default() {
    grep -oP "define\('$1',\s*'\K[^']*" "$CHECKER" 2>/dev/null | head -1
}
monthly_budget() {
    grep -oP "define\('MONTHLY_BUDGET_EUR',\s*\K[0-9.]+" "$CHECKER" 2>/dev/null | head -1
}

setting() {
    local from_conf; from_conf=$(conf_value "$1" || true)
    if [[ -n "$from_conf" ]]; then echo "$from_conf"; else php_default "$2"; fi
}

ENDPOINT=$(setting endpoint AI_API_ENDPOINT_DEFAULT)
MODEL=$(setting model AI_MODEL_DEFAULT)
TOKEN=$(setting token AI_API_TOKEN_DEFAULT)
COST=$(conf_value cost_per_call || echo "0.00034")
REASONING=$(conf_value reasoning_effort || echo "")
TIMEOUT=$(conf_value api_timeout || echo "20")

provider_name() {
    case "$1" in
        *ionos.com*)   echo "ionos" ;;
        *hetzner.com*) echo "hetzner" ;;
        *) echo "custom" ;;
    esac
}
ACTIVE=$(provider_name "$ENDPOINT")
BASE="${ENDPOINT%/chat/completions}"

mask_token() {
    local t="$1"
    if [[ -z "$t" ]]; then echo -e "${RED}nicht gesetzt${NC}"
    else echo "gesetzt (${t:0:3}…, ${#t} Zeichen)"; fi
}

# --- API-Aufrufe -------------------------------------------------------
list_models() {
    list_models_at "$BASE" "$1"
}
list_models_at() {
    curl -s --max-time 20 "$1/models" -H "Authorization: Bearer $2" \
        | jq -r '.data[]?.id' 2>/dev/null
}

# Welche der bekannten Adressen eines Anbieters antwortet mit diesem Token?
# Ohne Treffer die erste - der Test danach sagt dann, was nicht stimmt.
pick_endpoint() {
    local provider="$1" token="$2" ep code
    for ep in $(preset_endpoint "$provider") $(preset_endpoint_alternatives "$provider"); do
        code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 \
            "${ep%/chat/completions}/models" -H "Authorization: Bearer $token")
        if [[ "$code" == "200" ]]; then echo "$ep"; return 0; fi
    done
    preset_endpoint "$provider"
}

# Nach einem fehlgeschlagenen Test: Liegt es am Modellnamen? Dann die
# Liste zeigen, statt den Betreiber raten zu lassen.
show_models_hint() {
    local endpoint="$1" token="$2" provider="$3" found
    found=$(list_models_at "${endpoint%/chat/completions}" "$token")
    [[ -n "$found" ]] || return 0
    echo
    echo "Modelle bei $provider:"
    echo "$found" | sed 's/^/  /'
    echo
    echo "Waehlen mit:  --model <ID>"
}

# Datenschutzhinweis vor jedem Anbieter, der Mailinhalte neu bekommt.
# Kein Enter-Weiterklicken: der Anbietername muss getippt werden.
privacy_notice() {
    local provider="$1"
    echo -e "${RED}=== Datenschutzhinweis ===${NC}"
    echo
    echo "Inhalte fremder E-Mails gehen an $provider. Das ist eine Verarbeitung"
    echo "personenbezogener Daten Dritter. Vorher noetig:"
    echo
    echo "  - Auftragsverarbeitungsvertrag nach Art. 28 DSGVO mit dem"
    echo "    Anbieter, der diesen Dienst abdeckt"
    echo "  - Verarbeitungsverzeichnis nach Art. 30 anpassen"
    echo "  - Datenschutzerklaerung anpassen"
    echo "  - Hostest du Mail fuer andere: Unterauftragsverarbeiter anzeigen"
    echo
    if [[ "$provider" == "hetzner" ]]; then
        echo -e "${YELLOW}Zu Hetzner Inference im Besonderen:${NC} Seit 01.12.2026 ein bezahltes"
        echo "Angebot. Der AVV wird in der Hetzner Console geschlossen - pruefe,"
        echo "dass er fuer das Konto gilt, unter dem der Inference-Token laeuft."
        echo "Betrieben wird in europaeischen Rechenzentren (nicht zwingend in"
        echo "Deutschland), ohne SLA. Jeder Token hat ab Werk eine Ausgabengrenze"
        echo "von 10 EUR im Monat: ist sie erreicht, antwortet der Dienst nicht"
        echo "mehr - in der Hetzner Console anheben, wenn der Filter darauf laeuft."
        echo
    fi
    echo "Verstanden? Dann tippe den Anbieternamen: ${provider}"
    local confirm
    read -r -p "> " confirm
    if [[ "$confirm" != "$provider" ]]; then
        echo -e "${YELLOW}Abgebrochen${NC} - nichts geaendert"
        exit 1
    fi
    echo
}

# Neuen Token verdeckt abfragen. Prompt auf stderr, damit $(...) nur den
# Token einfaengt. Zeichen, die in provider.conf oder als PHP-String
# Aerger machen (Leerzeichen, Anfuehrungszeichen), werden abgewiesen -
# echte Token bestehen aus Buchstaben, Ziffern und . _ - ~ + / =.
read_new_token() {
    local t=""
    echo "Neuer API-Token fuer $1 (Eingabe wird nicht angezeigt):" >&2
    read -r -s -p "> " t
    echo >&2
    if [[ -z "$t" ]]; then
        echo -e "${RED}Kein Token - abgebrochen${NC}" >&2
        return 1
    fi
    if [[ ! $t =~ ^[A-Za-z0-9._~+/=-]+$ ]]; then
        echo -e "${RED}Der Token enthaelt Zeichen, die in keinem API-Token vorkommen${NC} (Leerzeichen? Anfuehrungszeichen?) - abgebrochen" >&2
        return 1
    fi
    printf '%s' "$t"
}

save_profile_token() {
    mkdir -p "$PROFILE_DIR"
    ( umask 077; printf '%s\n' "$2" > "$PROFILE_DIR/$1.token" )
    chmod 600 "$PROFILE_DIR/$1.token"
    chown root:root "$PROFILE_DIR/$1.token" 2>/dev/null || true
}

# Token fuer einen Anbieter: den gemerkten, sonst fragen.
provider_token() {
    local provider="$1" t=""
    if [[ -r "$PROFILE_DIR/$provider.token" ]]; then
        t=$(cat "$PROFILE_DIR/$provider.token")
        echo -e "${GREEN}[OK]${NC}   Gemerkten Token fuer $provider gefunden" >&2
    fi
    if [[ -z "$t" ]]; then
        echo "API-Token fuer $provider (Eingabe wird nicht angezeigt):" >&2
        read -r -s -p "> " t
        echo >&2
    fi
    printf '%s' "$t"
}

# Testanfrage. Prueft in einem Rutsch Endpoint, Token, Modell UND ob der
# Anbieter Structured Outputs beherrscht - genau die Frage, die sich sonst
# erst im Betrieb an fehlgeschlagenen Analysen zeigt.
test_call() {
    local endpoint="$1" token="$2" model="$3"
    curl -s --max-time 120 "$endpoint" \
        -H "Authorization: Bearer $token" -H 'Content-Type: application/json' \
        -d "$(jq -n --arg m "$model" --arg r "${REASONING:-}" '{
              model: $m,
              reasoning_effort: (if $r == "" then null else $r end),
              messages: [{role:"user", content:"Antworte im vorgegebenen Schema mit ok=true."}],
              max_completion_tokens: 200,
              response_format: {type:"json_schema", json_schema:{name:"probe", strict:true,
                schema:{type:"object", properties:{ok:{type:"boolean"}},
                        required:["ok"], additionalProperties:false}}}
            } | with_entries(select(.value != null))')"
}

run_test() {
    local endpoint="$1" token="$2" model="$3"
    local resp schema_ok=true

    echo -e "${DIM}Testanfrage an $model …${NC}"
    resp=$(test_call "$endpoint" "$token" "$model")

    if [[ -z "$resp" ]]; then
        echo -e "${RED}[FAIL]${NC} Keine Antwort - Endpoint nicht erreichbar?"
        return 1
    fi

    local err; err=$(echo "$resp" | jq -r '.error.message // empty' 2>/dev/null)
    if [[ -n "$err" ]]; then
        # Schema abgelehnt? Dann ohne Schema nachfassen - der Checker faellt
        # zur Laufzeit genauso zurueck, das ist kein Ausschlusskriterium.
        schema_ok=false
        resp=$(curl -s --max-time 30 "$endpoint" \
            -H "Authorization: Bearer $token" -H 'Content-Type: application/json' \
            -d "$(jq -n --arg m "$model" '{model:$m,
                  messages:[{role:"user",content:"Sag ok."}],
                  max_completion_tokens:50}')")
        err=$(echo "$resp" | jq -r '.error.message // empty' 2>/dev/null)
        if [[ -n "$err" ]]; then
            echo -e "${RED}[FAIL]${NC} $err"
            return 1
        fi
    fi

    echo "$resp" | jq -e '.choices[0].message' >/dev/null 2>&1 || {
        echo -e "${RED}[FAIL]${NC} Unerwartete Antwort:"
        echo "$resp" | head -c 400; echo
        return 1
    }

    echo -e "${GREEN}[OK]${NC}   Endpoint, Token und Modell arbeiten"
    if $schema_ok; then
        echo -e "${GREEN}[OK]${NC}   Structured Outputs (response_format) unterstuetzt"
    else
        echo -e "${YELLOW}[WARN]${NC} Kein response_format - der Checker faellt auf freies JSON zurueck"
    fi
    return 0
}

write_profile() {
    local endpoint="$1" model="$2" token="$3" cost="$4"
    local reasoning="${5-$REASONING}" timeout="${6-$TIMEOUT}"
    mkdir -p "$PROFILE_DIR"
    umask 077
    cat > "$CONF" <<EOF
; Aktives Anbieterprofil des AI-Spamfilters.
; Angelegt von ai-filter-model.sh - enthaelt einen API-Token, daher 0600.
; Loeschen oder "ai-filter-model.sh --reset" stellt den Auslieferungszustand her.
endpoint = $endpoint
model = $model
token = $token
cost_per_call = $cost
reasoning_effort = $reasoning
api_timeout = $timeout
EOF
    chmod 600 "$CONF"
    chown root:root "$CONF" 2>/dev/null || true
    # Token je Anbieter merken, damit ein Rueckwechsel nicht erneut fragt.
    local name; name=$(provider_name "$endpoint")
    printf '%s\n' "$token" > "$PROFILE_DIR/$name.token"
    chmod 600 "$PROFILE_DIR/$name.token"
    chown root:root "$PROFILE_DIR/$name.token" 2>/dev/null || true
}


# --- Die Timeout-Kette ------------------------------------------------
# Drei Uhren laufen gleichzeitig, und ihre Reihenfolge entscheidet, WIE
# der Filter kaputtgeht:
#
#   api_timeout  <  http_timeout  <  task_timeout
#
# Laeuft http_timeout zuerst ab, faellt das Lua-Modul offen aus und die
# Mail wird ohne KI-Bewertung zugestellt - unschoen, aber harmlos.
# Laeuft task_timeout zuerst ab, weist Rspamd die Mail per SOFT REJECT
# ab. Deshalb darf die Reihenfolge nie kippen, und deshalb setzt dieses
# Skript alle drei Werte gemeinsam statt einen einzeln.
HTTP_MARGIN=3      # was der Checker neben dem API-Aufruf noch braucht
TASK_MARGIN=8      # was Rspamd neben dem KI-Aufruf noch braucht

http_timeout_for() { echo $(( $1 + HTTP_MARGIN )); }
task_timeout_for() { echo $(( $1 + HTTP_MARGIN + TASK_MARGIN )); }

current_http_timeout() {
    local v=""
    [[ -f "$LUA_SETTINGS" ]] && v=$(sed -n 's/^[[:space:]]*http_timeout[[:space:]]*=[[:space:]]*\([0-9.]*\).*/\1/p' "$LUA_SETTINGS" | head -1)
    echo "${v:-?}"
}
current_task_timeout() {
    local v=""
    [[ -f "$RSPAMD_OPTIONS" ]] && v=$(sed -n 's/^[[:space:]]*task_timeout[[:space:]]*=[[:space:]]*\([0-9]*\).*/\1/p' "$RSPAMD_OPTIONS" | head -1)
    # Ohne eigenen Eintrag gilt mailcows Vorgabe.
    echo "${v:-25 (Vorgabe)}"
}

apply_timeout_chain() {
    local api="$1"
    local http; http=$(http_timeout_for "$api")
    local task; task=$(task_timeout_for "$api")

    # 1. Lua-Settings
    if [[ -f "$LUA_SETTINGS" ]]; then
        cp "$LUA_SETTINGS" "$LUA_SETTINGS.backup.$(date +%s)"
        sed -i "s/^\([[:space:]]*http_timeout[[:space:]]*=[[:space:]]*\)[0-9.]*.*/\1${http}.0,   -- muss unter task_timeout (${task}s) bleiben/" \
            "$LUA_SETTINGS"
        echo -e "${GREEN}[OK]${NC}   http_timeout = ${http}s  ($LUA_SETTINGS)"
    else
        echo -e "${YELLOW}[WARN]${NC} $LUA_SETTINGS fehlt - http_timeout nicht gesetzt"
    fi

    # 2. Rspamds globaler task_timeout. local.d ueberlebt mailcow-Updates.
    mkdir -p "$(dirname "$RSPAMD_OPTIONS")"
    touch "$RSPAMD_OPTIONS"
    if grep -q '^[[:space:]]*task_timeout' "$RSPAMD_OPTIONS"; then
        cp "$RSPAMD_OPTIONS" "$RSPAMD_OPTIONS.backup.$(date +%s)"
        sed -i "s/^\([[:space:]]*task_timeout[[:space:]]*=[[:space:]]*\)[0-9]*.*/\1${task}s;/" "$RSPAMD_OPTIONS"
    else
        printf '\n# Gesetzt von ai-filter-model.sh: muss ueber http_timeout des\n# AI-Filters liegen, sonst weist Rspamd langsame Mails per soft\n# reject ab statt sie unbewertet zuzustellen.\ntask_timeout = %ss;\n' \
            "$task" >> "$RSPAMD_OPTIONS"
    fi
    echo -e "${GREEN}[OK]${NC}   task_timeout = ${task}s  ($RSPAMD_OPTIONS)"

    # 3. Durchsatz. Der Engpass sind die PHP-Worker, nicht die Uhren - aber
    #    das Container-Neuerstellen und den Speicherbedarf entscheidet der
    #    Betreiber, nicht dieses Skript.
    local workers burst
    workers=$(grep -oP 'PHP_CLI_SERVER_WORKERS=\K[0-9]+' docker-compose.override.yml 2>/dev/null | head -1)
    workers=${workers:-4}
    burst=$(( workers * task / api ))
    if (( api > 10 )); then
        echo
        echo -e "${DIM}Durchsatz: ${workers} Worker a ${api}s bedienen etwa $(( workers * 60 / api )) Mails/Minute.${NC}"
        echo -e "${DIM}Ein Schwung von mehr als ~${burst} gleichzeitigen Mails laeuft in den${NC}"
        echo -e "${DIM}task_timeout. Falls das vorkommt, PHP_CLI_SERVER_WORKERS erhoehen:${NC}"
        echo -e "${DIM}  \$EDITOR $MAILCOW_DIR/docker-compose.override.yml${NC}"
        echo -e "${DIM}  $COMPOSE_CMD up -d ai-checker${NC}"
    fi
}

restart_rspamd() {
    echo -e "${DIM}Starte rspamd neu ...${NC}"
    $COMPOSE_CMD restart rspamd-mailcow >/dev/null 2>&1 \
        && echo -e "${GREEN}[OK]${NC}   rspamd neu gestartet" \
        || echo -e "${YELLOW}[WARN]${NC} Neustart fehlgeschlagen - bitte manuell: $COMPOSE_CMD restart rspamd-mailcow"
}

restart_checker() {
    echo -e "${DIM}Starte ai-checker neu …${NC}"
    $COMPOSE_CMD restart ai-checker >/dev/null 2>&1 \
        && echo -e "${GREEN}[OK]${NC}   ai-checker neu gestartet" \
        || echo -e "${YELLOW}[WARN]${NC} Neustart fehlgeschlagen - bitte manuell: $COMPOSE_CMD restart ai-checker"
}

# --- Aktionen ----------------------------------------------------------
case "$ACTION" in

status)
    echo
    echo -e "Aktiv:    ${GREEN}$ACTIVE${NC}$([[ -f $CONF ]] || echo -e " ${DIM}(Auslieferungszustand, kein Profil)${NC}")"
    echo    "Endpoint: $ENDPOINT"
    echo    "Modell:   $MODEL"
    echo -e "Token:    $(mask_token "$TOKEN")"
    echo    "Kosten:   $COST EUR pro Anfrage"
    echo    "Reasoning: ${REASONING:-(Vorgabe des Anbieters)}"
    echo    "Timeout:  ${TIMEOUT}s"
    if [[ -f "$SECOND_CONF" ]]; then
        SECOND_MODEL=$(sed -n 's/^[[:space:]]*model[[:space:]]*=[[:space:]]*//p' "$SECOND_CONF" | head -1)
        SECOND_EP=$(sed -n 's/^[[:space:]]*endpoint[[:space:]]*=[[:space:]]*//p' "$SECOND_CONF" | head -1)
        echo -e "Zweitmeinung: ${GREEN}$(provider_name "$SECOND_EP")${NC} ($SECOND_MODEL)$([[ -f $SECOND_CRON ]] || echo -e " ${YELLOW}- Cron fehlt, es wird nichts abgeholt${NC}")"
    else
        echo -e "Zweitmeinung: ${DIM}aus${NC}"
    fi
    if [[ -d "$PROFILE_DIR" ]]; then
        echo "Profile:  $(ls "$PROFILE_DIR"/*.token 2>/dev/null | xargs -rn1 basename | sed 's/\.token$//' | paste -sd', ' -)"
    fi
    echo
    echo -e "${DIM}ai-filter-model.sh --models   zeigt die verfuegbaren Modelle${NC}"
    echo
    ;;

models)
    [[ -n "$TOKEN" ]] || { echo -e "${RED}Kein Token gesetzt${NC}"; exit 1; }
    echo -e "${DIM}Modelle bei $ACTIVE:${NC}"
    found=$(list_models "$TOKEN")
    if [[ -z "$found" ]]; then
        echo -e "${RED}Keine Liste erhalten${NC} - Endpoint oder Token pruefen"
        exit 1
    fi
    echo "$found" | sed "s/^/  /; s|^  $MODEL\$|  * $MODEL|"
    echo
    echo -e "${DIM}* = aktiv${NC}"
    ;;

test)
    [[ -n "$TOKEN" ]] || { echo -e "${RED}Kein Token gesetzt${NC}"; exit 1; }
    run_test "$ENDPOINT" "$TOKEN" "$MODEL"
    ;;

setmodel)
    [[ -n "$ARG" ]] || { echo -e "${RED}--model braucht eine Modell-ID${NC}"; exit 1; }
    [[ -n "$TOKEN" ]] || { echo -e "${RED}Kein Token gesetzt${NC}"; exit 1; }
    echo
    echo "Wechsel: $MODEL  ->  $ARG"
    echo
    if ! run_test "$ENDPOINT" "$TOKEN" "$ARG"; then
        echo
        echo -e "${YELLOW}Nichts geaendert${NC} - der Filter laeuft weiter auf $MODEL"
        exit 1
    fi
    echo
    echo -e "${YELLOW}Hinweis:${NC} Die Schwellen des Filters (confidence >= 0.80, REJECT_FLOOR)"
    echo    "sind gegen das bisherige Modell kalibriert. Ein anderes Modell meint"
    echo    "mit derselben Zahl nicht dasselbe - beobachte ai-filter-log.sh -R."
    echo
    echo -e "${YELLOW}Hinweis:${NC} cost_per_call bleibt bei $COST EUR. Der Preis haengt am"
    echo    "Modell - passe ihn bei Bedarf an: ai-filter-model.sh --cost <EUR>"
    echo
    write_profile "$ENDPOINT" "$ARG" "$TOKEN" "$COST"
    echo -e "${GREEN}[OK]${NC}   Profil geschrieben: $MAILCOW_DIR/$CONF"
    restart_checker
    ;;

useprovider)
    preset_endpoint "$ARG" >/dev/null || {
        echo -e "${RED}Unbekannter Anbieter:${NC} ${ARG:-(leer)}"
        echo "Moeglich: ionos, hetzner"
        exit 1
    }
    NEW_MODEL="${MODEL_ARG:-$(preset_model "$ARG")}"
    NEW_COST=$(preset_cost "$ARG")

    if [[ "$ARG" == "$ACTIVE" ]]; then
        echo -e "${YELLOW}$ARG ist bereits aktiv${NC}"
        [[ -n "$MODEL_ARG" ]] && echo "Nur das Modell wechseln:  ai-filter-model.sh --model $MODEL_ARG"
        exit 0
    fi

    # Der Auslieferungszustand (IONOS) braucht keinen neuen Hinweis.
    if [[ "$ARG" != "ionos" ]]; then
        echo
        privacy_notice "$ARG"
    fi

    NEW_TOKEN=$(provider_token "$ARG")
    [[ -n "$NEW_TOKEN" ]] || { echo -e "${RED}Kein Token - abgebrochen${NC}"; exit 1; }
    NEW_ENDPOINT=$(pick_endpoint "$ARG" "$NEW_TOKEN")

    echo
    if ! run_test "$NEW_ENDPOINT" "$NEW_TOKEN" "$NEW_MODEL"; then
        show_models_hint "$NEW_ENDPOINT" "$NEW_TOKEN" "$ARG"
        echo
        echo -e "${YELLOW}Nichts geaendert${NC} - der Filter laeuft weiter auf $ACTIVE / $MODEL"
        exit 1
    fi

    # Alten Token sichern, damit --use ionos ohne Nachfrage zurueckfuehrt.
    if [[ -n "$TOKEN" ]]; then
        mkdir -p "$PROFILE_DIR"; umask 077
        printf '%s\n' "$TOKEN" > "$PROFILE_DIR/$ACTIVE.token"
        chmod 600 "$PROFILE_DIR/$ACTIVE.token"
        chown root:root "$PROFILE_DIR/$ACTIVE.token" 2>/dev/null || true
    fi

    write_profile "$NEW_ENDPOINT" "$NEW_MODEL" "$NEW_TOKEN" "$NEW_COST"
    echo
    echo -e "${GREEN}[OK]${NC}   $ACTIVE  ->  $ARG ($NEW_MODEL)"
    echo -e "${DIM}cost_per_call = $NEW_COST EUR (Schaetzung) - anpassen mit --cost${NC}"
    restart_checker
    ;;

second)
    if [[ -z "$ARG" ]]; then
        echo -e "${RED}--second braucht einen Anbieter${NC} (ionos, hetzner) oder off"
        exit 1
    fi

    if [[ "$ARG" == "off" ]]; then
        rm -f "$SECOND_CONF" "$SECOND_CRON"
        # Ohne Cron holt niemand mehr ab, was noch im Spool liegt - und
        # dort liegen Mailinhalte.
        rm -f data/logs/ai-checker/second-opinion/*.json data/logs/ai-checker/second-opinion/*.tmp 2>/dev/null
        echo -e "${GREEN}[OK]${NC}   Zweitmeinung aus, Warteschlange geleert"
        echo -e "${DIM}Die bisherigen Ergebnisse bleiben: ai-filter-compare.sh${NC}"
        exit 0
    fi

    preset_endpoint "$ARG" >/dev/null || {
        echo -e "${RED}Unbekannter Anbieter:${NC} $ARG"
        echo "Moeglich: ionos, hetzner, off"
        exit 1
    }
    if ! grep -q 'secondOpinionEnqueue' "$CHECKER" || [[ ! -f data/ai-checker/second-opinion.php ]]; then
        echo -e "${RED}Der installierte Checker kann noch keine Zweitmeinung.${NC}"
        echo "Zuerst aktualisieren:  ./install.sh --upgrade"
        exit 1
    fi

    if [[ "$ARG" == "$ACTIVE" ]]; then
        # Derselbe Anbieter, anderes Modell: Token und Adresse sind bekannt,
        # der Datenschutz ist schon geregelt.
        NEW_TOKEN="$TOKEN"
        NEW_ENDPOINT="$ENDPOINT"
        NEW_MODEL="${MODEL_ARG:-}"
        if [[ -z "$NEW_MODEL" || "$NEW_MODEL" == "$MODEL" ]]; then
            echo -e "${YELLOW}$MODEL laeuft bereits als erstes Modell${NC} - der Vergleich mit"
            echo "sich selbst sagt nichts. Ein anderes Modell waehlen:  --model <ID>"
            exit 1
        fi
    else
        echo
        echo -e "${DIM}Die Zweitmeinung aendert nichts an der Zustellung, schickt die Mails aber${NC}"
        echo -e "${DIM}zusaetzlich an einen zweiten Anbieter - der Datenschutz gilt genauso.${NC}"
        echo
        privacy_notice "$ARG"
        NEW_TOKEN=$(provider_token "$ARG")
        [[ -n "$NEW_TOKEN" ]] || { echo -e "${RED}Kein Token - abgebrochen${NC}"; exit 1; }
        NEW_ENDPOINT=$(pick_endpoint "$ARG" "$NEW_TOKEN")
        NEW_MODEL="${MODEL_ARG:-$(preset_model "$ARG")}"
    fi
    NEW_COST=$(preset_cost "$ARG")

    echo
    # Ohne reasoning_effort: der Anbieter nimmt seine Vorgabe. Einstellbar
    # in second-opinion.conf.
    if ! REASONING="" run_test "$NEW_ENDPOINT" "$NEW_TOKEN" "$NEW_MODEL"; then
        show_models_hint "$NEW_ENDPOINT" "$NEW_TOKEN" "$ARG"
        echo
        echo -e "${YELLOW}Nichts geaendert${NC}"
        exit 1
    fi

    SECOND_BUDGET=10
    umask 077
    cat > "$SECOND_CONF" <<EOF
; Zweitmeinung des AI-Spamfilters: ein zweites Modell bewertet dieselben
; Mails mit, ohne an der Zustellung etwas zu aendern.
; Angelegt von ai-filter-model.sh - enthaelt einen API-Token, daher 0600.
; Ausschalten: ai-filter-model.sh --second off   Auswerten: ai-filter-compare.sh
endpoint = $NEW_ENDPOINT
model = $NEW_MODEL
token = $NEW_TOKEN
; Geschaetzte Kosten je Mail und Monatsbudget in EUR. Ist das Budget
; aufgebraucht, pausiert die Zweitmeinung bis zum Monatsersten.
cost_per_call = $NEW_COST
monthly_budget = $SECOND_BUDGET
; low | medium | high, leer = Vorgabe des Anbieters
reasoning_effort =
; Sekunden. Kein Rspamd wartet darauf - ob das Modell fuer den Betrieb
; schnell genug waere, zeigt ai-filter-compare.sh.
timeout = 60
EOF
    chmod 600 "$SECOND_CONF"
    chown root:root "$SECOND_CONF" 2>/dev/null || true
    if [[ "$ARG" != "$ACTIVE" ]]; then
        mkdir -p "$PROFILE_DIR"
        printf '%s\n' "$NEW_TOKEN" > "$PROFILE_DIR/$ARG.token"
        chmod 600 "$PROFILE_DIR/$ARG.token"
        chown root:root "$PROFILE_DIR/$ARG.token" 2>/dev/null || true
    fi

    cat > "$SECOND_CRON" <<'CRON'
# Zweitmeinung des AI-Spamfilters: arbeitet minuetlich die Warteschlange ab.
# Angelegt von ai-filter-model.sh --second, entfernt von --second off.
* * * * * root /usr/local/bin/ai-filter-compare.sh --run >/dev/null 2>&1
CRON
    chmod 644 "$SECOND_CRON"
    umask 022

    echo
    echo -e "${GREEN}[OK]${NC}   Zweitmeinung: $ARG ($NEW_MODEL)"
    echo    "       Zustellung bleibt bei: $ACTIVE ($MODEL)"
    echo    "       Budget: $SECOND_BUDGET EUR/Monat, etwa $(awk -v b="$SECOND_BUDGET" -v c="$NEW_COST" 'BEGIN{ if (c > 0) printf "%d", b/c; else printf "unbegrenzt viele" }') Mails"
    echo    "       Einstellungen: $MAILCOW_DIR/$SECOND_CONF"
    echo
    echo    "Der Checker legt ab sofort jede frisch bewertete Mail in die Warteschlange,"
    echo    "minuetlich holt sie ein Cron-Lauf ab. Erste Ergebnisse in ein, zwei Minuten:"
    echo    "  ai-filter-compare.sh"
    ;;

settoken)
    # Fuer einen abgelaufenen oder widerrufenen Token (HTTP 401 im
    # errors.log, "api-error-http-401" in ai-filter-test.sh). Vorher ging
    # das nur mit sed: --use fragt nur beim Anbieterwechsel nach einem
    # Token und nimmt selbst dann den gemerkten - genau den kaputten.
    echo
    echo "Anbieter: $ACTIVE   Modell: $MODEL"
    echo -e "Bisher:   $(mask_token "$TOKEN")"
    echo
    NEW_TOKEN=$(read_new_token "$ACTIVE") || exit 1
    echo
    if ! run_test "$ENDPOINT" "$NEW_TOKEN" "$MODEL"; then
        echo
        echo -e "${YELLOW}Nichts geaendert${NC} - der bisherige Token bleibt eingetragen"
        exit 1
    fi

    if [[ -f "$CONF" ]]; then
        # Profil aktiv: dort steht der Token, der gilt.
        write_profile "$ENDPOINT" "$MODEL" "$NEW_TOKEN" "$COST"
        echo -e "${GREEN}[OK]${NC}   Token in $CONF ersetzt"
    else
        # Auslieferungszustand: der Token steht als Konstante im Checker.
        # Dort liest ihn auch install.sh --upgrade wieder aus.
        ESCAPED=$(printf '%s' "$NEW_TOKEN" | sed -e 's/[\&|]/\\&/g')
        cp -p "$CHECKER" "$CHECKER.backup.$(date +%s)"
        sed -i "s|define('AI_API_TOKEN_DEFAULT', *'[^']*')|define('AI_API_TOKEN_DEFAULT', '$ESCAPED')|" "$CHECKER"
        if ! grep -qF "define('AI_API_TOKEN_DEFAULT', '$NEW_TOKEN')" "$CHECKER"; then
            echo -e "${RED}[FAIL]${NC} Konnte den Token in $CHECKER nicht eintragen"
            exit 1
        fi
        echo -e "${GREEN}[OK]${NC}   Token in $CHECKER ersetzt (Sicherung daneben)"
    fi
    save_profile_token "$ACTIVE" "$NEW_TOKEN"
    # Kein Neustart noetig: der Checker liest beides bei jeder Mail neu.
    echo -e "${DIM}Gilt ab der naechsten Mail. Pruefen: ai-filter-test.sh${NC}"
    ;;

secondtoken)
    if [[ ! -f "$SECOND_CONF" ]]; then
        echo -e "${YELLOW}Keine Zweitmeinung eingeschaltet${NC} - nichts zu ersetzen"
        exit 1
    fi
    S_ENDPOINT=$(sed -n 's/^[[:space:]]*endpoint[[:space:]]*=[[:space:]]*//p' "$SECOND_CONF" | head -1)
    S_MODEL=$(sed -n 's/^[[:space:]]*model[[:space:]]*=[[:space:]]*//p' "$SECOND_CONF" | head -1)
    S_REASONING=$(sed -n 's/^[[:space:]]*reasoning_effort[[:space:]]*=[[:space:]]*//p' "$SECOND_CONF" | head -1)
    S_PROVIDER=$(provider_name "$S_ENDPOINT")
    echo
    echo "Zweitmeinung: $S_PROVIDER   Modell: $S_MODEL"
    echo
    NEW_TOKEN=$(read_new_token "$S_PROVIDER") || exit 1
    echo
    if ! REASONING="$S_REASONING" run_test "$S_ENDPOINT" "$NEW_TOKEN" "$S_MODEL"; then
        echo
        echo -e "${YELLOW}Nichts geaendert${NC} - der bisherige Token bleibt eingetragen"
        exit 1
    fi
    TMP=$(mktemp "$SECOND_CONF.XXXXXX")
    awk -v t="$NEW_TOKEN" '/^[[:space:]]*token[[:space:]]*=/ { print "token = " t; next } { print }' "$SECOND_CONF" > "$TMP"
    chmod 600 "$TMP"
    chown root:root "$TMP" 2>/dev/null || true
    mv "$TMP" "$SECOND_CONF"
    [[ "$S_PROVIDER" != "custom" ]] && save_profile_token "$S_PROVIDER" "$NEW_TOKEN"
    echo -e "${GREEN}[OK]${NC}   Token der Zweitmeinung ersetzt - gilt ab dem naechsten Cron-Lauf"
    ;;

setcost)
    if [[ ! $ARG =~ ^[0-9]+([.][0-9]+)?$ ]]; then
        echo -e "${RED}--cost braucht eine Zahl${NC}, z.B. 0.0016 (oder 0 fuer kostenlos)"
        exit 1
    fi

    BUDGET=$(monthly_budget)
    BUDGET=${BUDGET:-50}

    echo
    echo "Kosten pro Anfrage: $COST  ->  $ARG EUR"
    if [[ "$ARG" == "0" || "$ARG" == "0.0" ]]; then
        echo "Budgetbremse: aus (kostenloser Anbieter)"
    else
        # Die Bremse zaehlt Anfragen, nicht Euro - also ausrechnen, wie
        # viele das beim neuen Preis sind. Sonst ist die Zahl bedeutungslos.
        echo "Budgetbremse: $BUDGET EUR entsprechen jetzt $(awk -v b="$BUDGET" -v c="$ARG" 'BEGIN{printf "%d", b/c}') Anfragen pro Monat"
    fi
    echo

    write_profile "$ENDPOINT" "$MODEL" "$TOKEN" "$ARG"
    echo -e "${GREEN}[OK]${NC}   Profil aktualisiert"
    restart_checker
    ;;

setreasoning)
    if [[ ! $ARG =~ ^(low|medium|high)$ ]]; then
        echo -e "${RED}--reasoning braucht low, medium oder high${NC}"
        exit 1
    fi
    echo
    echo "Reasoning: ${REASONING:-(Vorgabe)}  ->  $ARG"
    echo -e "${DIM}Antwortzeit messen ...${NC}"
    START=$(date +%s)
    if ! REASONING="$ARG" run_test "$ENDPOINT" "$TOKEN" "$MODEL" >/dev/null 2>&1; then
        echo -e "${RED}[FAIL]${NC} Testanfrage fehlgeschlagen - nichts geaendert"
        exit 1
    fi
    ELAPSED=$(( $(date +%s) - START ))
    echo -e "${GREEN}[OK]${NC}   Testanfrage in ${ELAPSED}s"
    # Eine Messung, die ueber dem Timeout liegt, wuerde im Betrieb jede
    # Mail unbewertet lassen - lieber hier sagen als spaeter im Log finden.
    # Ein Drittel Luft auf die Messung: die Antwortzeit schwankt, und ein
    # knapp bemessenes Budget faellt genau bei Last aus.
    SUGGEST=$(( (ELAPSED * 4 + 2) / 3 ))
    if (( ELAPSED > TIMEOUT )); then
        echo -e "${YELLOW}[WARN]${NC} laenger als das Budget von ${TIMEOUT}s - so bleibt jede Mail unbewertet."
        echo    "        Passend waere:  ai-filter-model.sh --timeout $SUGGEST"
    elif (( ELAPSED * 4 > TIMEOUT * 3 )); then
        echo -e "${YELLOW}[HINWEIS]${NC} nur wenig Luft zum Budget von ${TIMEOUT}s."
        echo    "        Mehr Reserve mit:  ai-filter-model.sh --timeout $SUGGEST"
    fi
    write_profile "$ENDPOINT" "$MODEL" "$TOKEN" "$COST" "$ARG" "$TIMEOUT"
    echo -e "${GREEN}[OK]${NC}   Profil aktualisiert"
    restart_checker
    ;;

settimeout)
    if [[ ! $ARG =~ ^[0-9]+$ ]] || (( ARG < 5 )); then
        echo -e "${RED}--timeout braucht eine ganze Zahl ab 5${NC}"
        exit 1
    fi
    if (( ARG > 120 )); then
        echo -e "${RED}Ueber 120s ist keine sinnvolle Zustellzeit mehr${NC}"
        exit 1
    fi

    NEW_HTTP=$(http_timeout_for "$ARG")
    NEW_TASK=$(task_timeout_for "$ARG")

    echo
    echo "Timeout-Kette:"
    printf '  %-14s %11ss  ->  %4ss   (Profil)\n'       'api_timeout'  "$TIMEOUT" "$ARG"
    printf '  %-14s %12s  ->  %4ss   (Lua-Settings)\n'  'http_timeout' "$(current_http_timeout)" "$NEW_HTTP"
    printf '  %-14s %12s  ->  %4ss   (rspamd)\n'        'task_timeout' "$(current_task_timeout)" "$NEW_TASK"
    echo
    echo -e "${DIM}Reihenfolge bleibt gewahrt: laeuft die Zeit ab, faellt der Filter${NC}"
    echo -e "${DIM}offen aus und die Mail wird zugestellt - kein soft reject.${NC}"
    echo

    write_profile "$ENDPOINT" "$MODEL" "$TOKEN" "$COST" "$REASONING" "$ARG"
    echo -e "${GREEN}[OK]${NC}   api_timeout = ${ARG}s  ($CONF)"
    apply_timeout_chain "$ARG"
    restart_checker
    restart_rspamd
    ;;

reset)
    if [[ ! -f "$CONF" ]]; then
        echo -e "${YELLOW}Kein Profil vorhanden${NC} - laeuft bereits im Auslieferungszustand"
        exit 0
    fi
    rm -f "$CONF"
    echo -e "${GREEN}[OK]${NC}   Profil entfernt, zurueck auf $(php_default AI_MODEL_DEFAULT)"
    echo -e "${DIM}Gemerkte Token bleiben unter $PROFILE_DIR liegen.${NC}"
    restart_checker
    ;;

esac
