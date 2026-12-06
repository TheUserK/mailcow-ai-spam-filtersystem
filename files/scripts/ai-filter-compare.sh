#!/bin/bash
# Vergleicht das erste Modell (das, nach dem zugestellt wird) mit der
# Zweitmeinung (ai-filter-model.sh --second ...). Beide haben dieselbe Mail
# mit demselben Prompt bewertet; verglichen wird, wo die Mail gelandet ist
# bzw. gelandet waere - Posteingang, Junk, abgewiesen.

set -uo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; DIM='\033[2m'; NC='\033[0m'

MODE=summary
COUNT=30
DAYS=""
ALL_PAIRS=0

usage() {
    cat <<'USAGE'
Usage: ai-filter-compare.sh [OPTIONS]

  (no option)     summary: agreement, where mails would have landed,
                  latency, tokens, errors
  -d, --diff      mails that would have landed elsewhere with the second
                  model (inbox / junk / reject) - the list to read
  -c, --category  mails where the two models chose different categories
  -e, --errors    failed second-opinion calls (timeouts, HTTP errors, ...)
  -n N            number of entries for -d / -c / -e (default 30)
  --days N        only the last N days
  -a, --all       all model pairs - by default only the pair of the newest
                  entry counts (older pairs are listed, not mixed in)
  -r, --raw       raw JSON lines of the second-opinion log
  --run           work off the queue once (cron does this every minute)
  -h, --help      this text

Turn the second opinion on with:
  ai-filter-model.sh --second hetzner --model zai-org/GLM-5.3-Flash
and off again with:
  ai-filter-model.sh --second off

MAILCOW_DIR can be set to point at a mailcow installation elsewhere.
USAGE
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        -d|--diff) MODE=diff; shift ;;
        -c|--category) MODE=category; shift ;;
        -e|--errors) MODE=errors; shift ;;
        -n) COUNT="${2:-30}"; shift 2 ;;
        --days) DAYS="${2:-}"; shift 2 ;;
        -a|--all) ALL_PAIRS=1; shift ;;
        -r|--raw) MODE=raw; shift ;;
        --run) MODE=run; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Unknown option: $1"; echo; usage; exit 1 ;;
    esac
done

if [[ -z "${MAILCOW_DIR:-}" ]]; then
    for dir in /opt/mailcow-dockerized /opt/mailcow; do
        [[ -f "$dir/mailcow.conf" ]] && MAILCOW_DIR="$dir" && break
    done
fi
[[ -n "${MAILCOW_DIR:-}" ]] || { echo -e "${RED}Mailcow directory not found${NC}"; exit 1; }
cd "$MAILCOW_DIR" || exit 1

SECOND_CONF="data/ai-checker/second-opinion.conf"
LOG="data/logs/ai-checker/second-opinion.log"
SPOOL="data/logs/ai-checker/second-opinion"
BUDGET_FILE="data/logs/ai-checker/second_opinion_budget.json"

# --- Cron: Warteschlange abarbeiten -------------------------------------
if [[ "$MODE" == "run" ]]; then
    # Aus: nichts zu tun. Liegen trotzdem Auftraege da, raeumt der Worker
    # sie beim naechsten Lauf mit Zweitmeinung weg - hier gibt es keinen.
    if [[ ! -f "$SECOND_CONF" ]]; then
        rm -f "$SPOOL"/*.json "$SPOOL"/*.tmp 2>/dev/null
        exit 0
    fi
    if docker compose version >/dev/null 2>&1; then COMPOSE_CMD="docker compose"
    elif command -v docker-compose >/dev/null 2>&1; then COMPOSE_CMD="docker-compose"
    else exit 1; fi
    # 50 s Arbeit pro Minute; ein laengerer Lauf sperrt den naechsten aus.
    exec $COMPOSE_CMD exec -T ai-checker php /app/second-opinion.php --seconds 50
fi

command -v jq >/dev/null || { echo -e "${RED}jq is required${NC} - apt install jq"; exit 1; }

# Rotierte Logs mitlesen, aelteste zuerst - wie ai-filter-log.sh.
log_sources() {
    local f n
    for f in "$LOG".[0-9]*; do
        [[ -e "$f" ]] || continue
        n=${f#"$LOG".}
        n=${n%%.*}
        [[ $n =~ ^[0-9]+$ ]] && printf '%s\t%s\n' "$n" "$f"
    done | sort -k1,1rn | cut -f2-
    [[ -f "$LOG" ]] && echo "$LOG"
}

read_logs() {
    local f
    while IFS= read -r f; do
        case "$f" in
            *.gz) zcat -- "$f" 2>/dev/null ;;
            *)    cat  -- "$f" 2>/dev/null ;;
        esac
    done
}

SINCE_FILTER='true'
if [[ -n "$DAYS" ]]; then
    [[ $DAYS =~ ^[0-9]+$ ]] || { echo -e "${RED}--days braucht eine Zahl${NC}"; exit 1; }
    SINCE=$(( $(date +%s) - DAYS * 86400 ))
    SINCE_FILTER="((.timestamp // \"\") | sub(\"\\\\+00:00$\"; \"Z\") | (try fromdateiso8601 catch 0)) >= $SINCE"
fi

# Welches Modellpaar? Nach einem Wechsel (--use / --second) stehen im
# selben Log Zeilen verschiedener Paare. Gemischt gezaehlt ergibt das
# Unsinn: Am 06.12. zeigte die Uebersicht nach dem Umstieg auf Flash +
# GLM-5.3 die 92 Zeilen des Laufs gpt-oss gegen Flash - beschriftet mit den
# neuen Namen, bepreist mit dem neuen Preis. Deshalb zaehlt nur das Paar
# der neuesten Zeile; die anderen werden genannt (alle: --all).
PAIR_FN='def pair: "\(.primary.model // "?") + \(.second.model // "?")";'

all_entries() {
    log_sources | read_logs | jq -c "select($SINCE_FILTER)" 2>/dev/null
}

CURRENT_PAIR=""
if [[ $ALL_PAIRS -eq 0 ]]; then
    CURRENT_PAIR=$(log_sources | read_logs | tail -n 1 | jq -r "$PAIR_FN"' pair' 2>/dev/null)
fi

entries() {
    if [[ -n "$CURRENT_PAIR" ]]; then
        all_entries | jq -c --arg p "$CURRENT_PAIR" "$PAIR_FN"' select(pair == $p)'
    else
        all_entries
    fi
}

# Hinweis auf ausgeblendete Paare (stderr-frei, eine Zeile je Paar).
other_pairs_note() {
    [[ -n "$CURRENT_PAIR" ]] || return 0
    local others
    others=$(all_entries | jq -r --arg p "$CURRENT_PAIR" "$PAIR_FN"' select(pair != $p) | pair' \
        | sort | uniq -c | sort -rn)
    [[ -n "$others" ]] || return 0
    echo -e "${DIM}Ausgeblendet (andere Modellpaare, ansehen mit --all):${NC}"
    echo "$others" | while read -r n pair; do
        echo -e "${DIM}  $(printf '%5s' "$n")  ${pair/ + / gegen }${NC}"
    done
}

if [[ -z "$(log_sources)" ]]; then
    if [[ -f "$SECOND_CONF" ]]; then
        echo -e "${YELLOW}Noch keine Ergebnisse.${NC} Die Zweitmeinung ist an; der Cron holt die"
        echo "Warteschlange minuetlich ab. In ein, zwei Minuten noch einmal schauen."
        echo "Wartend: $(ls "$SPOOL"/*.json 2>/dev/null | wc -l) Mails"
    else
        echo -e "${YELLOW}Keine Zweitmeinung.${NC} Einschalten mit:"
        echo "  ai-filter-model.sh --second hetzner --model zai-org/GLM-5.3-Flash"
    fi
    exit 0
fi

TIME_FN='def localtime:
  if test("\\+00:00$") or test("Z$")
  then (sub("\\+00:00$";"Z") | fromdateiso8601 | strflocaltime("%d.%m. %H:%M"))
  else (.[8:10] + "." + .[5:7] + ". " + .[11:16])
  end;'

# Eine Zeile je Mail: erstes Urteil, zweites Urteil, Betreff.
render_pairs() {
    jq -r "$TIME_FN"'
      def v: "\(.category // "-") \((.confidence // 0) * 100 | round)% \(.outcome // "-")"
             + (if .reject_eligible then "!" else "" end);
      [ (.timestamp | localtime),
        (.rspamd_score | tostring),
        (.primary | v),
        (.second | v),
        (.from // "-"),
        (.subject // "")
      ] | @tsv' \
    | awk -F'\t' '{ printf "%-12s %6s  %-28s %-28s %-30s %s\n", $1,$2,$3,$4,$5,$6 }'
}

pairs_header() {
    echo -e "${DIM}$(printf '%-12s %6s  %-28s %-28s %-30s %s' Zeit Rspamd 'Erstes Modell' 'Zweitmeinung' Von Betreff)${NC}"
    echo -e "${DIM}Urteil = Kategorie, Confidence, wo die Mail landet (! = Ablehnung freigegeben)${NC}"
}

case "$MODE" in

raw)
    entries | tail -n "$COUNT" | jq .
    ;;

diff)
    other_pairs_note
    pairs_header
    entries | jq -c 'select(.second.status == "ok" and .primary.outcome != .second.outcome)' \
        | tail -n "$COUNT" | render_pairs
    ;;

category)
    other_pairs_note
    pairs_header
    entries | jq -c 'select(.second.status == "ok" and .primary.category != .second.category)' \
        | tail -n "$COUNT" | render_pairs
    ;;

errors)
    echo -e "${DIM}$(printf '%-12s %-12s %8s  %s' Zeit Status 'ms' Meldung)${NC}"
    entries | jq -r "$TIME_FN"'
        select(.second.status != "ok")
        | [ (.timestamp | localtime), .second.status,
            ((.second.latency_ms // "") | tostring),
            (.second.error // .second.finish_reason // "") ] | @tsv' \
        | tail -n "$COUNT" \
        | awk -F'\t' '{ printf "%-12s %-12s %8s  %s\n", $1,$2,$3,$4 }'
    ;;

summary)
    API_TIMEOUT=$(sed -n 's/^[[:space:]]*api_timeout[[:space:]]*=[[:space:]]*//p' data/ai-checker/provider.conf 2>/dev/null | head -1)
    API_TIMEOUT=${API_TIMEOUT:-20}

    entries | jq -s -r --argjson timeout "$API_TIMEOUT" '
      def pct($p): if length == 0 then null else sort | .[((length - 1) * $p | floor)] end;
      def ms: if . == null then "-" else "\(. / 1000 * 10 | round / 10) s" end;
      def avg: if length == 0 then null else (add / length | round) end;
      def share($n; $of): if $of == 0 then "-" else "\($n * 1000 / $of | round / 10) %" end;
      # Hetzner-Listenpreise (EUR je Mio. Token, exkl. USt., Stand 12/2026).
      # Gecachte Eingabe ist billiger - hier nicht abgezogen, also eher zu hoch.
      def price($m):
        ($m | ascii_downcase) as $l
        | if ($l | test("glm-5\\.3-flash")) then [0.10, 0.40]
          elif ($l | test("glm-5\\.3")) then [0.63, 2.52]
          elif ($l | test("kolibri")) then [0.07, 0.28]
          else null end;

      . as $all
      | ($all | map(select(.second.status == "ok"))) as $ok
      | ($ok | length) as $n
      | ($all | map(.second.model // "?") | unique) as $smodels
      | ($all | map(.primary.model // "?") | unique) as $pmodels
      | (if ($smodels | length) == 1 then $smodels[0] else "gemischt: \($smodels | join(", "))" end) as $smodel
      | (if ($pmodels | length) == 1 then $pmodels[0] else "gemischt: \($pmodels | join(", "))" end) as $pmodel
      | [ "Zeitraum:      \($all[0].timestamp[0:16] | sub("T"; " ")) bis \($all[-1].timestamp[0:16] | sub("T"; " ")) (UTC)",
          "Erstes Modell: \($pmodel)  (danach wird zugestellt)",
          "Zweitmeinung:  \($smodel)",
          "Mails:         \($all | length) eingereiht, \($n) verglichen, \(($all | length) - $n) ohne Zweitmeinung",
          "",
          "Wo waere die Mail gelandet?   Zeilen = erstes Modell, Spalten = Zweitmeinung",
          "               inbox     junk   reject",
          ( ["inbox", "junk", "reject"][] as $p
            | "  \($p | . + "          " | .[0:10])"
              + ( ["inbox", "junk", "reject"]
                  | map(. as $s | $ok | map(select(.primary.outcome == $p and .second.outcome == $s)) | length
                        | tostring | ("        " + .)[-8:] + " ")
                  | join("")) ),
          "",
          "Gleiches Ergebnis:  \(share($ok | map(select(.primary.outcome == .second.outcome)) | length; $n))",
          "Gleiche Kategorie:  \(share($ok | map(select(.primary.category == .second.category)) | length; $n))",
          "Zweitmeinung strenger (spaeter gelandet):  \($ok | map(select(
              ({"inbox":0,"junk":1,"reject":2}[.second.outcome] // 0) > ({"inbox":0,"junk":1,"reject":2}[.primary.outcome] // 0))) | length)",
          "Zweitmeinung milder (frueher gelandet):    \($ok | map(select(
              ({"inbox":0,"junk":1,"reject":2}[.second.outcome] // 0) < ({"inbox":0,"junk":1,"reject":2}[.primary.outcome] // 0))) | length)",
          "Nur die Zweitmeinung haette abgewiesen:    \($ok | map(select(.second.outcome == "reject" and .primary.outcome != "reject")) | length)",
          "",
          "Haeufigste Kategorie-Wechsel (erstes -> zweites):",
          ( $ok | map(select(.primary.category != .second.category) | "\(.primary.category) -> \(.second.category)")
            | group_by(.) | map({k: .[0], n: length}) | sort_by(-.n) | .[0:8]
            | if length == 0 then "  keine" else map("  \(.n | tostring | ("    " + .)[-4:])  \(.k)")[] end ),
          "",
          "Antwortzeit         Median      95 %      max",
          ( [["erstes Modell", ($ok | map(.primary.latency_ms // empty))],
             ["Zweitmeinung",  ($ok | map(.second.latency_ms // empty))]][]
            | "  \(.[0] | . + "              " | .[0:15])"
              + "\(.[1] | pct(0.5) | ms | ("        " + .)[-8:])  \(.[1] | pct(0.95) | ms | ("        " + .)[-8:])  \(.[1] | max | ms | ("        " + .)[-8:])" ),
          "",
          "Tokens je Mail      Eingabe  Ausgabe  davon Reasoning",
          ( [["erstes Modell", ($ok | map(.primary.usage // {}))],
             ["Zweitmeinung",  ($ok | map(.second.usage // {}))]][]
            | "  \(.[0] | . + "              " | .[0:15])"
              + "\(.[1] | map(.prompt // empty) | avg | tostring | ("        " + .)[-8:]) "
              + "\(.[1] | map(.completion // empty) | avg | tostring | ("        " + .)[-8:]) "
              + "\(.[1] | map(.reasoning // empty) | avg | tostring | ("        " + .)[-8:])" ),
          ( (if ($smodels | length) == 1 then price($smodel) else null end) as $pr
            | if $pr == null then empty else
                ($ok | map(((.second.usage.prompt // 0) * $pr[0] + (.second.usage.completion // 0) * $pr[1]) / 1000000)) as $c
                | "  Zweitmeinung kostet nach Listenpreis etwa \(if ($c | length) == 0 then "-" else ($c | add / length * 100000 | round / 100000 | tostring) end) EUR je Mail"
              end ),
          "",
          "Ohne Zweitmeinung (Grund):",
          ( $all | map(select(.second.status != "ok") | .second.status) | group_by(.) | map("  \(length | tostring | ("    " + .)[-4:])  \(.[0])")
            | if length == 0 then "  keine" else .[] end ),
          "",
          ( ($ok | map(.second.latency_ms // empty) | pct(0.95)) as $p95
            | if $p95 != null and $p95 > $timeout * 1000
              then "ACHTUNG: 95 % der Antworten brauchen bis \($p95 | ms) - mehr als das Zeitlimit des Betriebs (\($timeout) s). So waere jede zwanzigste Mail unbewertet. Kleineres reasoning_effort in second-opinion.conf probieren."
              else empty end ),
          ( $all | map(select(.second.status == "parse-error" and .second.finish_reason == "length")) | length
            | if . > 0 then "ACHTUNG: \(.) Antworten brachen am Token-Limit ab - das Modell denkt zu lange. reasoning_effort = low in second-opinion.conf setzen." else empty end )
        ] | .[]'

    echo
    other_pairs_note
    QUEUED=$(ls "$SPOOL"/*.json 2>/dev/null | wc -l)
    echo -e "${DIM}Warteschlange: $QUEUED Mails$([[ -f $BUDGET_FILE ]] && echo ", Budget diesen Monat: $(jq -r '"\(.calls) Aufrufe, ~\(.estimated_cost_eur // 0) EUR"' "$BUDGET_FILE" 2>/dev/null)")${NC}"
    [[ -f "$SECOND_CONF" ]] || echo -e "${DIM}Zweitmeinung ist aus - das sind die bisherigen Ergebnisse.${NC}"
    echo -e "${DIM}Abweichungen im Einzelnen:  ai-filter-compare.sh --diff${NC}"
    ;;

esac
