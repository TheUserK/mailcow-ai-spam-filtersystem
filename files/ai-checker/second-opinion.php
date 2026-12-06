<?php
// =====================================================================
//  Zweitmeinung: arbeitet die Auftraege ab, die der Checker fuer ein
//  zweites Modell in SECOND_OPINION_SPOOL abgelegt hat.
//
//  Laeuft IM ai-checker-Container, gestartet minuetlich per Cron ueber
//  "ai-filter-compare.sh --run" (docker compose exec). Damit belegt der
//  Aufruf beim zweiten Anbieter nie einen der PHP_CLI_SERVER_WORKERS, die
//  Rspamd bedienen: Ist der zweite Anbieter langsam oder weg, staut sich
//  hoechstens der Spool, und den begrenzt SECOND_OPINION_SPOOL_MAX.
//
//  Je Auftrag:
//   - dieselbe Anfrage wie beim ersten Modell (aiRequestPayload(): Wort
//     fuer Wort derselbe Prompt), nur Endpoint/Modell/Token getauscht,
//   - die Antwort durch dieselbe Bewertung wie im Betrieb
//     (scoreAiAnalysis(), Whitelist, Skala des Postfachs) - verglichen
//     wird also, wo die Mail GELANDET waere, nicht nur, was das Modell
//     gesagt hat,
//   - eine Zeile in SECOND_OPINION_LOG mit beiden Urteilen nebeneinander,
//   - der Auftrag wird geloescht. Er enthaelt Mailinhalt.
//
//  Nichts davon schreibt in den Verdict-Cache, die Latenzstatistik, die
//  Beziehungsdatenbank oder errors.log des Betriebs.
//
//  Aufruf:  php second-opinion.php [--seconds 55]
// =====================================================================
if (PHP_SAPI !== 'cli') {
    http_response_code(404);
    exit;
}

define('AI_FILTER_LIBRARY', true);
define('AI_SECOND_OPINION_RUN', true);
require __DIR__ . '/ai-mail-checker.php';

$seconds = 55;
foreach ($argv as $i => $arg) {
    if ($arg === '--seconds' && isset($argv[$i + 1])) {
        $seconds = max(5, (int)$argv[$i + 1]);
    }
}
$deadline = microtime(true) + $seconds;

if (!is_dir(SECOND_OPINION_SPOOL)) {
    exit(0);
}

// Ein Lauf zur Zeit. Dauert einer laenger als eine Minute, steigt der
// naechste Cron-Aufruf einfach aus.
$lock = @fopen(SECOND_OPINION_SPOOL . '/.lock', 'c');
if ($lock === false || !flock($lock, LOCK_EX | LOCK_NB)) {
    exit(0);
}

// Abgeschaltet, aber noch Auftraege da? Dann liegen dort Mailinhalte, die
// niemand mehr abholt - weg damit.
if (!secondOpinionEnabled()) {
    foreach (array_merge(glob(SECOND_OPINION_SPOOL . '/*.json') ?: [], glob(SECOND_OPINION_SPOOL . '/*.tmp') ?: []) as $file) {
        @unlink($file);
    }
    exit(0);
}

$conf = [
    'endpoint'  => secondOpinionSetting('endpoint'),
    'model'     => secondOpinionSetting('model'),
    'token'     => secondOpinionSetting('token'),
    'reasoning' => secondOpinionSetting('reasoning_effort'),
    // Kein Rspamd wartet auf diese Antwort - das Zeitlimit darf grosszuegig
    // sein. Ob das Modell fuer den Betrieb schnell genug waere, steht in
    // latency_ms und wird erst in ai-filter-compare.sh beurteilt.
    'timeout'   => secondOpinionSetting('timeout') !== '' ? max(5, (int)secondOpinionSetting('timeout')) : 60,
    'cost'      => secondOpinionSetting('cost_per_call') !== '' ? (float)secondOpinionSetting('cost_per_call') : 0.0,
    'budget'    => secondOpinionSetting('monthly_budget') !== '' ? (float)secondOpinionSetting('monthly_budget') : 10.0,
];

// Hetzner erlaubt 100 Anfragen pro Minute und Modell. Ein Abstand von
// 0,7 s haelt einen einzelnen Lauf sicher darunter.
$minGap = 0.7;
$lastCall = 0.0;

while (microtime(true) < $deadline) {
    $jobs = glob(SECOND_OPINION_SPOOL . '/*.json') ?: [];
    if (empty($jobs)) {
        break;
    }
    sort($jobs);   // Dateiname beginnt mit dem Zeitstempel: aelteste zuerst

    foreach ($jobs as $file) {
        if (microtime(true) >= $deadline) {
            break 2;
        }
        $raw = @file_get_contents($file);
        // Sofort loeschen, nicht erst nach dem Aufruf: Ein Auftrag, an dem
        // der Lauf abstuerzt, soll nicht jede Minute wiederkommen.
        @unlink($file);
        $job = is_string($raw) ? json_decode($raw, true) : null;
        if (!is_array($job) || !is_array($job['mail'] ?? null) || !is_array($job['local'] ?? null)) {
            continue;
        }

        if (time() - (int)($job['queued'] ?? 0) > SECOND_OPINION_MAX_AGE) {
            appendLogLine(SECOND_OPINION_LOG, secondOpinionBaseLine($job, $conf) + [
                'second' => ['model' => $conf['model'], 'status' => 'stale'],
            ]);
            continue;
        }

        if (!secondOpinionBudgetTake($conf)) {
            appendLogLine(SECOND_OPINION_LOG, secondOpinionBaseLine($job, $conf) + [
                'second' => ['model' => $conf['model'], 'status' => 'budget'],
            ]);
            continue;
        }

        $wait = $lastCall + $minGap - microtime(true);
        if ($wait > 0) {
            usleep((int)($wait * 1000000));
        }
        $lastCall = microtime(true);

        try {
            $second = secondOpinionAsk($job, $conf);
        } catch (Throwable $e) {
            $second = [
                'model'  => $conf['model'],
                'status' => 'exception',
                'error'  => mb_substr($e->getMessage(), 0, 200),
            ];
        }
        appendLogLine(SECOND_OPINION_LOG, secondOpinionBaseLine($job, $conf) + ['second' => $second]);
    }
}
exit(0);

// ---------------------------------------------------------------------

function secondOpinionBaseLine(array $job, array $conf) {
    $mail = $job['mail'];
    $primary = is_array($job['primary'] ?? null) ? $job['primary'] : [];
    $primary = ['model' => (string)($job['model'] ?? ''), 'endpoint' => (string)($job['endpoint'] ?? '')] + $primary;
    return [
        'timestamp'     => date('c'),
        'id'            => (string)($job['id'] ?? ''),
        'queued'        => date('c', (int)($job['queued'] ?? time())),
        'from'          => anonymizeAddress((string)($mail['from'] ?? '')),
        'subject'       => LOG_SUBJECT ? mb_substr(cleanTextValue((string)($mail['subject'] ?? '')), 0, 150) : '',
        'rspamd_score'  => round(floatval($mail['rspamd_score_raw'] ?? $mail['rspamd_score'] ?? 0), 2),
        'thresholds'    => [
            'junk'   => round(floatval($mail['thresholds']['junk'] ?? JUNK_FLOOR), 2),
            'reject' => round(floatval($mail['thresholds']['reject'] ?? REJECT_THRESHOLD), 2),
        ],
        'primary'       => $primary,
    ];
}

// Zaehlt Aufrufe pro Monat, wie checkBudget() im Betrieb - nur mit eigenem
// Topf, damit die Zweitmeinung nie das Budget des ersten Modells aufzehrt.
function secondOpinionBudgetTake(array $conf) {
    if ($conf['cost'] <= 0) {
        return true;
    }
    $month = date('Y-m');
    $state = json_decode((string)@file_get_contents(SECOND_OPINION_BUDGET_FILE), true);
    if (!is_array($state) || ($state['month'] ?? '') !== $month) {
        $state = ['month' => $month, 'calls' => 0];
    }
    // Aufsummiert, nicht Aufrufe mal aktueller Preis: Nach einem Modell-
    // wechsel (06.12.: Flash -> GLM-5.3, 0.0018 -> 0.010) wurden sonst alle
    // bisherigen Aufrufe des Monats mit dem neuen Preis nachberechnet.
    $spent = isset($state['estimated_cost_eur'])
        ? floatval($state['estimated_cost_eur'])
        : (int)$state['calls'] * $conf['cost'];
    if ($spent + $conf['cost'] > $conf['budget'] + 1e-9) {
        return false;
    }
    $state['calls'] = (int)$state['calls'] + 1;
    $state['estimated_cost_eur'] = round($spent + $conf['cost'], 4);
    @file_put_contents(SECOND_OPINION_BUDGET_FILE, json_encode($state), LOCK_EX);
    return true;
}

function secondOpinionAsk(array $job, array $conf) {
    $mail  = $job['mail'];
    $local = $job['local'];
    $out   = ['model' => $conf['model'], 'endpoint' => parse_url($conf['endpoint'], PHP_URL_HOST) ?: ''];

    $payload = aiRequestPayload($mail, $local, $conf['model'], $conf['reasoning']);

    // Ein Versuch. Nur ein abgelehntes Schema wird einmal ohne
    // response_format wiederholt - wie im Betrieb.
    $schemaDropped = false;
    for ($round = 0; $round < 2; $round++) {
        $ch = curl_init($conf['endpoint']);
        curl_setopt_array($ch, [
            CURLOPT_POST           => true,
            CURLOPT_POSTFIELDS     => json_encode($payload, JSON_UNESCAPED_UNICODE | JSON_UNESCAPED_SLASHES | JSON_INVALID_UTF8_SUBSTITUTE),
            CURLOPT_HTTPHEADER     => [
                'Authorization: Bearer ' . $conf['token'],
                'Content-Type: application/json',
            ],
            CURLOPT_RETURNTRANSFER => true,
            CURLOPT_TIMEOUT        => $conf['timeout'],
            CURLOPT_CONNECTTIMEOUT => CONNECT_TIMEOUT,
            CURLOPT_SSL_VERIFYPEER => true,
        ]);
        $started  = microtime(true);
        $body     = curl_exec($ch);
        $httpCode = (int)curl_getinfo($ch, CURLINFO_HTTP_CODE);
        $curlErr  = curl_error($ch);
        $curlNo   = curl_errno($ch);
        unset($ch);
        $latency  = (int)round((microtime(true) - $started) * 1000);

        if ($httpCode === 400 && !$schemaDropped && isset($payload['response_format'])) {
            unset($payload['response_format']);
            $schemaDropped = true;
            continue;
        }
        break;
    }

    $out['latency_ms']     = $latency;
    $out['schema_dropped'] = $schemaDropped;

    if ($httpCode !== 200) {
        $err = json_decode((string)$body, true);
        $out['status'] = $httpCode !== 0 ? 'http-' . $httpCode
            : ($curlNo === CURLE_OPERATION_TIMEDOUT ? 'timeout' : 'unreachable');
        $out['error']  = mb_substr((string)($err['error']['message'] ?? $err['message'] ?? $curlErr), 0, 200);
        return $out;
    }

    $parsed = parseAiAnswer($body);
    $out['usage'] = aiUsage($parsed['response']);
    if ($parsed['analysis'] === null) {
        $out['status']        = 'parse-error';
        $out['finish_reason'] = (string)($parsed['response']['choices'][0]['finish_reason'] ?? '?');
        $out['content']       = mb_substr($parsed['content'], 0, 200);
        return $out;
    }

    // Dieselbe Strecke wie im Router: Bewertung, Whitelist, Skala des
    // Postfachs. recordDelivery() fehlt mit Absicht - es schreibt.
    $GLOBALS['secondOpinionNotes'] = [];
    $requestId = (string)($job['id'] ?? '');
    $scored = scoreAiAnalysis($mail, $local, $parsed['analysis'], $requestId);
    $scored = applyWhitelistDecision($scored, whitelistDecision($mail, $local, $scored));
    $scored['score']          = realScoreDelta($mail, $scored['score']);
    $scored['api_latency_ms'] = $latency;
    $scored['api_usage']      = $out['usage'];
    $scored['ai_reasoning']   = cleanTextValue($parsed['analysis']['reasoning'] ?? '');

    return $out + secondOpinionVerdict($mail, $scored) + [
        'status'    => 'ok',
        'recovered' => $parsed['recovered'],
        'notes'     => array_values(array_unique($GLOBALS['secondOpinionNotes'])),
    ];
}
