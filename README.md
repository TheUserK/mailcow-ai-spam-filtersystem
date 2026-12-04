# Mailcow AI Spam Filter

AI-powered spam filter for Mailcow using IONOS AI Model Hub. Detects sophisticated spam, phishing, CEO fraud, and scams that traditional filters miss.

**Built for GDPR/DSGVO setups** - AI processing runs in German data centers (IONOS Frankfurt/Berlin). It is not "compliant" out of the box: you are the controller, so you still need a DPA/AVV with IONOS, an entry in your records of processing (Art. 30) and a line in your privacy policy. See [Privacy & GDPR/DSGVO](#privacy--gdprdsgvo).

> [!CAUTION]
> **This filter rejects mail, and rejected mail is gone.**
>
> With the shipped defaults (`AI_MAY_REJECT = true`), mail that meets
> [all of these conditions](docs/CONFIGURATION.md#categories-and-how-hard-each-may-be-treated)
> is scored past Rspamd's reject threshold and refused during the SMTP
> transaction. There is no copy in any mailbox. The sending server gets a
> bounce — a person may notice it and call you, an automated sender will not
> notice at all.
>
> To run without that, set `AI_MAY_REJECT` to `false` in
> `ai-mail-checker.php` and restart the container. Qualifying mail is then
> capped below the threshold and only marked as spam.
>
> Either way, **every** candidate is written to `errors.log` with its
> category, confidence and evidence. That log is the only trace a rejected
> mail leaves. Read it.

> [!IMPORTANT]
> **Mail content leaves your server.** For every mail that reaches the AI
> stage, the sender, the subject and up to 3000 characters of the body are
> transmitted to IONOS. Most mail never gets that far, and outgoing mail from
> your own users is never sent at all — but what is sent, is sent.
>
> If you run this for anybody other than yourself, you are the controller
> under GDPR. A data processing agreement with IONOS, an entry in your records
> of processing and a line in your privacy policy are your responsibility, not
> this project's. See [Privacy & GDPR/DSGVO](#privacy--gdprdsgvo) for the full
> list.

> [!NOTE]
> Provided as is under the MIT license, without warranty of any kind. You
> decide whether it fits your setup, and you operate it at your own risk.
> Test it with `log_only_mode = true` before pointing production mail at it.

## Features

- **AI-Powered Analysis** - Uses GPT-OSS-120B (120B parameters) for context-aware detection
- **Processing in Germany** - The AI provider is IONOS (Frankfurt/Berlin), no US transfer
- **Additive scoring** - The AI and the local heuristics only ever add a graduated, signed score (positive = spam, negative = ham) to Rspamd's own metric; Rspamd's own thresholds make the final call. The score a category may contribute is capped as a *total*, so protected categories - transactional mail, personal mail, solicited newsletters - cannot be rejected no matter how badly the AI misjudges them.
- **Two paths to rejection, both gated** - Either a structural signal independent of the model agrees (brand impersonation, a hijacked reply-to, a dangerous attachment, a fabricated ticket number, a link to the real brand domain from an unrelated sender, and others - eleven classes in total), or the model itself is very confident (≥90%) *and* Rspamd's own score clears a real bar on its own (the AI's contribution alone is capped well under the reject threshold, so Rspamd has to agree independently either way). Both paths additionally require: no trusted-sender match, no reply to an existing thread, no verified brand sender.
- **Cases the filter is unsure about get reported, not just logged** - `ai-filter-report.sh` collects contradictions (a phishing verdict on a clean sender, structural evidence on a mail that scored negative, ...) and mails them on weekdays. Newly added evidence classes start on probation - counted, reported, but unable to reject on their own until proven.
- **Looks inside attachments that act when opened** - an HTML page with a rebuilt login form, an SVG with a script, a calendar invite carrying a link or call-back number. The checker counts what can be counted (password field, obfuscated script, redirect) and shows the model a skeleton of the file, not its content. It also uses what Rspamd already knows about archives, macros and hidden text.
- **Recognises a campaign by its text** - the same advertisement from four rotating throwaway domains is one campaign, however clean each domain looks.
- **Does not trust a platform for its users' text** - a genuine PayPal invoice or DocuSign request whose note says "call this number" is judged on that note, not on PayPal's signature.
- **Spots lookalikes of your own domains** - `rnoving-pictures.de` writing to accounting.
- **Learns from what recipients do with their mail** - whether something was subscribed to is not written in a mail, but it is in the mailbox. `ai-filter-feedback.sh` reads header fields only (no subject, no body) from Inbox and Junk each night: mail a recipient moved out of Junk marks the sender as wanted, mail moved in by hand as unwanted - for every mailbox on the server, newest decision first, a user's own decision before anyone else's. The checker also counts how long an authenticated sender has been arriving in that recipient's inbox. Active by default; `AI_FILTER_RELATIONSHIP_MODE=shadow` only records and shows in `stats.log` what it would have done. See [CONFIGURATION.md](docs/CONFIGURATION.md#recipient-relationship-ai-filter-feedbacksh-relationshipsqlite).
- **A whitelist that still notices a hijacked account** - `ai-filter-whitelist.sh add supplier.example` promises delivery: mail from that sender reaches the inbox even when Rspamd or the AI call it spam. Unlike mailcow's own whitelist, the sender has to authenticate for that domain (DMARC, or aligned DKIM/SPF), and the promise is broken only by strong signs that the account itself is being abused - a virus, an executable attachment, a link on a phishing/malware list, or a confident phishing/fraud verdict backed by a structural signal such as a hijacked reply-to. The model alone never breaks it.
- **Trusted sender profiles** - Known shippers, marketplaces, banks and telecoms get a safe local auto-pass (no AI call, no cost) when auth is strong and headers/links align - extendable via `trusted_sender_profiles.json`.
- **Uses Rspamd's own URL reputation** - Spamhaus DBL, SURBL, URIBL, OpenPhish, PhishTank and the fresh-domain zone are queried by stock mailcow anyway; their results are folded into the analysis as risk flags. No extra service, no additional lookups, no new dependency.
- **Brand-impersonation detection, two mechanisms** - A short hand-curated list of real domains per brand catches typosquats and foreign-domain claims; a separately generated list of several thousand brand names (from the Majestic Million, see below) catches the model's own claimed-brand text against a domain that has nothing to do with it. Federated brand names (Sparkasse, Volksbank, Sparda - hundreds of independently run banks sharing one name) are deliberately excluded from the single-domain check, which is structurally wrong for that shape.
- **Fishy-TLD scoring and greylisting** - A small, operator-editable score bump for sender domains on frequently-abused top-level domains (`.shop`, `.top`, `.icu`, ...), and greylisting for anything Rspamd already finds middling - both cheap, both never block on their own.
- **The filter knows what you actually do** - Each of your own domains is classified once from its own website, and that one-line description goes into every prompt. It catches a class of fraud nothing else sees: mail that addresses you as the *provider* of a service you do not offer - a room booking at a software company, sent from a hijacked but perfectly authenticated account. Confirmations for services you bought elsewhere (hotel, flight, invoice) are explicitly excluded - every company books hotels.
- **Sender-domain reputation, primarily as a number** - Every sender domain's global web-link ranking (Majestic Million, the full list) goes into the prompt so the model can weigh it itself. A domain established enough to rank in the top few hundred thousand worldwide is hard to fake quickly - that holds regardless of how promotional a legitimate retailer's subject line sounds. The only hard cutoff is a reject-safety guard: a strongly authenticated Top-100,000 sender with a lone `foreign-domain` brand mismatch is still junked, but needs a second strong signal before irreversible SMTP rejection. It is not a Ham or newsletter allowance.
- **Transactional consistency guard** - A strongly authenticated invoice, statement, security code, or new-device notice whose claimed identity matches the sender, with no list headers, warning signal, or foreign target, cannot be pushed into junk by an unstable AI verdict alone. The guard gives no Ham credit and never rescues Rspamd's own score: it only caps the AI-added part just below the junk threshold, and every hit is logged and reported for review.
- **Internal-mail detection** - Mail between two local Mailcow domains skips analysis entirely (queries the Mailcow DB for active domains).
- **Low False Positives** - "When in doubt, it's legitimate" is the guiding rule of both the local checks and the AI prompt. A fixture corpus (`tests/`) built from real false positives and real catches guards against regressions on every change.
- **Untouched by mailcow updates** - Installed into `plugins.d/`, which mailcow's update never writes to, so there is no loader line that can go missing
- **Budget Protection** - Monthly spending limits with automatic tracking
- **Privacy-conscious defaults** - Inbound mail only (your users' outgoing mail is never sent to the AI), no mail content in the logs by default, 30-day retention

## Detection Categories

`legitimate`, `transactional`, `personal`, `newsletter`, `marketing`, `clickbait`, `spam`, `pharma`, `phishing`, `fraud`

`legitimate`, `transactional` and `personal` are protected: they can only be rejected if brand impersonation co-occurs with a second independent strong signal.

## Requirements

- Mailcow dockerized installation
- IONOS account with AI Model Hub access ([Get API key](https://dcd.ionos.com/))
- Docker Compose V2
- Root access

## Quick Start

```bash
# Clone anywhere on your server
git clone https://github.com/TheUserK/mailcow-ai-spam-filtersystem.git
cd mailcow-ai-spam-filtersystem

# Install (auto-detects Mailcow directory)
sudo ./install.sh
```

The installer will:
1. Auto-detect your Mailcow installation
2. Ask for your IONOS API key
3. Embed it directly into the deployed `ai-mail-checker.php`
4. Install all components
5. Optionally start the filter

**Before you point real mail at it:** set `log_only_mode = true` in
`ai-filter-settings.lua`. The filter then runs and logs its verdicts without
changing delivery, so you can see what it would do to your actual mail flow
first. Turn it off once the results look right to you.

Rejection is active out of the box — see the warning at the top of this file
if that is not what you want.

## Configuration

There is no `config.ini` anymore. All settings live as plain constants near the
top of the deployed checker script:

`/opt/mailcow-dockerized/data/ai-checker/ai-mail-checker.php`

```php
define('AI_API_ENDPOINT_DEFAULT', 'https://openai.inference.de-txl.ionos.com/v1/chat/completions');
define('AI_API_TOKEN_DEFAULT', '...');   // filled in by install.sh
define('AI_MODEL_DEFAULT', 'openai/gpt-oss-120b');
define('MONTHLY_BUDGET_EUR', 50);
define('MAX_SPAM_POINTS', 4.0);         // max score for regular spam/marketing
define('MAX_HAM_POINTS', 3.0);          // max score deduction for confident ham
define('MAX_PHISHING_POINTS', 10.0);    // max score for phishing/fraud - deliberately below Rspamd's reject threshold (15)
```

Edit the file directly and restart the container. To add your own trusted senders (business partners, internal tools, ...) without touching the code, copy `trusted_sender_profiles.json.example` to `trusted_sender_profiles.json` in the same directory and list their domains.

Rspamd-side behavior (which score range triggers an AI call, log-only mode, sender whitelist that skips the AI call entirely) is configured in `/opt/mailcow-dockerized/data/conf/rspamd/lua/ai-filter-settings.lua`.

### Changing the model or the AI provider

Don't edit the endpoint by hand - use the helper. It verifies every change
against the live API first, and writes nothing if the test request fails:

```bash
ai-filter-model.sh                          # what is active right now
ai-filter-model.sh --models                 # what this provider offers
ai-filter-model.sh --model Qwen/Qwen3.5-397B-A17B
ai-filter-model.sh --cost 0.0016            # price per call, feeds the budget guard
ai-filter-model.sh --reasoning low          # less thinking, much faster answers
ai-filter-model.sh --timeout 25             # how long the API may take
ai-filter-model.sh --token                  # new API token (expired/revoked) - tested first
ai-filter-model.sh --test                   # probe without changing anything
ai-filter-model.sh --reset                  # back to the shipped defaults
```

The choice is stored in `data/ai-checker/provider.conf` (root, `0600` - it
holds your API token) and takes precedence over the `_DEFAULT` constants above.
Because it is a separate file, `install.sh --reinstall` cannot silently reset it.

The API is OpenAI-compatible, so other providers work too:

```bash
ai-filter-model.sh --use hetzner                               # preset: GLM 5.3 Flash
ai-filter-model.sh --use hetzner --model zai-org/GLM-5.3       # or pick the model in one go
```

If the test request fails because of the model name, the script lists the
models the provider offers instead of making you guess.

> [!WARNING]
> Switching provider means mail content is sent to a **different processor**.
> That needs an Art. 28 GDPR data processing agreement with them, an update to
> your Art. 30 records and to your privacy policy - before you switch, not
> after. The script states this and requires you to type the provider name; it
> cannot be waved through with Enter.

Each provider keeps its own token, so switching back does not ask again. If a
provider does not support structured outputs, the checker notices the `400` and
retries once without the schema rather than failing the analysis.

See [docs/CONFIGURATION.md](docs/CONFIGURATION.md) for the full reference.

### Trying another model first: the second opinion

Every threshold in this filter is calibrated against the model it runs on. A
different model means something else by the same `0.90`, so switching blind
can turn a junked mail into a rejected one. Before switching, let the new model
judge the same mail alongside the current one:

```bash
ai-filter-model.sh --second hetzner --model zai-org/GLM-5.3-Flash
ai-filter-compare.sh              # agreement, where mail would have landed, latency, tokens
ai-filter-compare.sh --diff       # every mail that would have landed elsewhere - read these
ai-filter-model.sh --second off
```

Delivery stays with the active model. The checker only drops a job into a
queue and answers Rspamd as before; a cron job picks the queue up every minute
inside the container, sends the **identical prompt** to the second model, runs
its answer through the same scoring, whitelist and per-mailbox thresholds, and
logs both verdicts side by side (`second-opinion.log`). The PHP workers that
serve Rspamd never wait for the second provider - if it is slow or down, only
the queue grows, and that is capped. It has its own monthly budget (10 EUR by
default) and does not touch the primary one.

The second opinion sends mail content to a second processor, so the same
privacy rules apply as for a switch; the script says so and asks you to type
the provider name. See [docs/CONFIGURATION.md](docs/CONFIGURATION.md#second-opinion-second-opinionconf).

## How It Works

```
Incoming Email
     |
Rspamd (Traditional Filters, Score: -10 to 15)
     |
AI Content Filter (if score between -10.0 and 15.0)
     |
Internal-mail check (both sides on a local Mailcow domain, sender verified?) -> skip, score 0
     |
Local precheck (trusted sender profile + strong auth + aligned headers?) -> auto-pass, score 0
     |
AI Analysis (GPT-OSS-120B, German data center) -> graduated score, positive or negative
     |
Score is ADDED to Rspamd's metric (the checker sets no action itself)
     |
Rspamd decides: Pass / Quarantine / Reject, based on the total score
```

## Monitoring

```bash
ai-filter-log.sh                  # Recent verdicts, newest last
ai-filter-log.sh -R               # Only mail that qualifies for rejection
ai-filter-log.sh -c clickbait     # Only one category
ai-filter-log.sh -f               # Follow live
ai-filter-log.sh -r -n 40         # Raw JSON, same as tail | jq
ai-filter-log.sh -n 500           # Reaches back into the rotated logs (7 days)
ai-filter-log.sh -e               # errors.log instead

ai-filter-stats.sh                # Summary: sources, categories, score spread, budget
ai-filter-compare.sh              # Active model vs. second opinion (if switched on)
ai-filter-test.sh                 # End-to-end check against the running checker
ai-filter-healthcheck.sh          # Health check (can run via cron)
ai-filter-model.sh                # Which model/provider is active
ai-filter-report.sh               # Cases where the filter contradicts itself
ai-filter-brands.sh --status      # Brand-domain list: size, age, last update
ai-filter-brands.sh               # Regenerate it (downloads the Majestic Million, ~80 MB)
ai-filter-context.sh --status     # What your own domains are classified as
ai-filter-context.sh              # Classify domains that have no entry yet
ai-filter-update-image.sh --status  # PHP version and age of the ai-checker image
ai-filter-whitelist.sh list       # Senders that are always delivered
ai-filter-feedback.sh --status    # What recipients rescued from / moved to Junk
ai-filter-version.sh              # Is a newer version available? (weekly mail, installs nothing)
ai-filter-whitelist.sh check ADDR # Does an entry apply, and what happened to the last mails
ai-filter-rank.sh --status        # Domain-rank database: size, age
ai-filter-rank.sh --show DOMAIN   # Look up one domain's rank
install.sh --check                # Same health check
```

Timestamps are printed in the server's local time. The checker itself writes
UTC, which is worth knowing when comparing against Rspamd's log.

### Sender history

`install.sh` enables two Rspamd modules that answer, locally, the question every
false positive this week came down to: *do we know this sender?*

- `replies` remembers the Message-IDs of mail you send and raises `REPLY` when
  something answers it. The strongest local ham signal there is.
- `known_senders` keeps a Redis record of senders seen before - deliberately
  only for **freemail** domains. A company domain carries reputation, DKIM and
  DMARC; gmail.com with millions of accounts carries none, and that is where
  the spam in this mailbox comes from. So the absence of `KNOWN_SENDER` on a
  business domain means nothing at all, and is not reported as a first contact.

Both are passed to the model as hints, **not** into the rejection logic, and
that is deliberate: most phishing here arrives from compromised accounts of real
organisations you may well have corresponded with. A known sender is a reason to
lean towards ham, never a free pass. Expiry is raised to 30 days - nobody
answers a quotation within 24 hours.

Neither module talks to anything outside your server.

### Brand-domain list, fishy TLDs, greylisting

`ai-filter-brands.sh` downloads the [Majestic Million](https://majestic.com/reports/majestic-million)
(top 1M sites by referring domains, CC BY 3.0 - free including commercial use,
attribution given here) and extracts brand-name tokens with their real domain
into `data/ai-checker/brand_domains.txt`. The checker uses this to catch a
mail that *claims* to be from a brand ("Ihre DHL Sendung...") sent from a
domain that has nothing to do with it - independent of the small hand-curated
brand list used for typosquat detection.

Candidate names come from the configured Top-N range, but same-name domains
are resolved against the full Million. A token such as `expert` can therefore
map to both `expert.ru` and `expert.de` instead of whichever domain happened
to rank first; unrelated senders claiming that name are still detected.

This list is generated locally on your server and is **not shipped in the
repo** - only the generator script is. `install.sh` builds it once on
install and schedules a weekly refresh (`/etc/cron.d/ai-filter-brands`,
Sundays 04:00). To run it by hand:

```bash
ai-filter-brands.sh              # download + rebuild (~80 MB download)
ai-filter-brands.sh --status     # size and age of the current list
ai-filter-brands.sh --debug      # read/kept/dropped counts, for troubleshooting
```

An install with fewer than 1000 entries is treated as damaged by `install.sh
--upgrade` and rebuilt automatically.

`AI_FILTER_FISHY_TLD` (weight 2.5, checked in the filter's own Lua module)
adds a small score bump for sender domains on top-level domains that are
frequently abused for spam (`.shop`, `.top`, `.icu`, ...). The list is yours
to edit: `data/conf/rspamd/custom/ai-filter-tlds.map`, re-read within a
minute. Never enough on its own to change the outcome.

Up to 11.10. this was a multimap rule appended to mailcow's own
`local.d/multimap.conf`, pointing at a map in `data/conf/rspamd/` - a folder
mailcow does not mount into the container, so Rspamd logged "map file is not
found" and the rule never fired. Editing a file from mailcow's repository
also made `update.sh` carry a local commit that could end in a merge
conflict. `install.sh --upgrade` moves the map to `custom/` (your additions
included) and removes the old rule from `multimap.conf`, leaving that file as
mailcow shipped it (a backup is kept next to it).

Greylisting (`greylisting.conf`, threshold 4.0) delays first-contact mail
that Rspamd already finds middling by a few minutes - long enough that most
spam sources, which never retry, give up. Legitimate senders retry
automatically and are not asked twice. This adds latency to some first
contacts, which is worth knowing if you have time-sensitive inbound mail.

### What your own business actually does

Until now the filter judged every mail without knowing who it was for. That
blind spot is what one campaign lives on: on 04.09. four nearly identical
German room-booking enquiries arrived within twenty minutes - from a British
accountancy firm, a Portuguese IT company, a Romanian hotel and a Brazilian
oil mill. Every sender domain real, every one properly authenticated (hijacked
accounts), Rspamd unremarkable, the model's verdict "personal" at -2.16. The
only thing wrong with them: the recipient does not rent out rooms.

`ai-filter-context.sh` fetches each of your own domains' website, follows only
links that actually appear on the page (same domain, nothing guessed), and has
the model describe in one sentence what the business does. The result lands in
`data/ai-checker/business_context.json` and goes into every later prompt.

```bash
ai-filter-context.sh              # classify domains that have no entry yet
ai-filter-context.sh --refresh    # redo all of them
ai-filter-context.sh --status     # what is currently stored
```

`install.sh` runs it once and schedules a weekly pass so domains you add to
mailcow later get picked up; anything still missing an entry also shows up in
the contradiction report. **Read the result once** - the model only sees a
website and can be wrong. To correct an entry, edit its description and set
`"manuell": true`; no later run will touch it again. A domain with no
reachable website is recorded as private, which is a usable statement in
itself.

What matters is the *role*, not the topic: being asked to provide something
you don't offer is the signal. A hotel confirmation, a flight ticket or an
invoice for something you bought yourself is ordinary business mail and is
explicitly excluded, as are applications, press enquiries and official mail.

### Sender-domain reputation

The brand list above is a yes/no check: is this domain one of a known set.
For catching false spam verdicts on legitimate senders, a fixed list is the
wrong shape - Tchibo and zooplus are well-known German retailers, but rank
far outside any sensible "top N" cutoff, because Majestic Million measures
*worldwide* linkage, and a national retailer's backlinks stay mostly
national. Raising the cutoff enough to include them pulls in far more noise
than value long before it reaches domains that are only prominent within one
country.

`ai-filter-rank.sh` sidesteps the cutoff problem for ordinary scoring: it
stores the *rank itself*, for the full Majestic Million (all ~1 million domains,
CC BY 3.0 - same source and licensing as the brand list, generated locally,
not shipped), and lets the model weigh the number - "global rank 23,080,
.de-rank 572" carries very different weight than "not listed", without the
code drawing an arbitrary Ham/marketing line. The one cutoff is the narrow
irreversible-reject guard described above; it changes neither category nor
score.

A million rows is too many for a PHP array without a real memory cost - the
checker runs 4 request workers in parallel, each with its own process
memory, so a million-entry array would cost roughly 120 MB *per worker*
(measured), not once. The database is SQLite instead: each lookup reads only
the handful of pages it needs from disk, and the OS page cache is shared
across all 4 workers automatically. Measured cost: near-zero PHP memory,
well under a millisecond per lookup.

```bash
ai-filter-rank.sh              # download + rebuild (~80 MB download)
ai-filter-rank.sh --status     # size and age of the current database
ai-filter-rank.sh --show DOMAIN
```

`install.sh` builds it once and schedules a weekly refresh. A good rank is
not immunity from a hijacked account - an established domain stays
established even when its mailbox is compromised - so this is prompt
context for the model's own judgment, not a code-level exemption from
anything else the filter checks.

### Senders that must always arrive (whitelist)

Putting a sender on mailcow's own whitelist switches filtering off for it
completely - including the day its mailbox gets hijacked and sends "our bank
details have changed, please pay by Friday". `ai-filter-whitelist.sh` keeps
its own list with a different promise: **delivered, unless there are strong
signs the account is being abused.**

```bash
ai-filter-whitelist.sh add supplier.example "main supplier"   # domain incl. subdomains
ai-filter-whitelist.sh add jane.doe@gmail.example              # a single address
ai-filter-whitelist.sh remove supplier.example
ai-filter-whitelist.sh list
ai-filter-whitelist.sh check invoices@supplier.example         # applies? last verdicts?
ai-filter-whitelist.sh mailcow [--import]                      # show / copy mailcow's list
```

- **Delivered means delivered.** The filter forces Rspamd's action to "no
  action": no junk folder, no greylisting, no rejection - regardless of
  Rspamd's score or a lower per-mailbox threshold. A virus scanner or another
  module that has already set an action keeps it.
- **The sender has to prove who it is.** The entry applies only if the From
  domain passes DMARC, or - for domains without a DMARC policy - carries an
  aligned DKIM signature or SPF pass. A forged `From: supplier.example` gets
  normal filtering.
- **What breaks the promise.** On its own: a virus, an executable attachment
  (`.exe`, `.js`, `.iso`, ... - not an `Invoice.zip`), a link on a
  phishing/malware list. Otherwise only a phishing/fraud verdict with at least
  90 % confidence **plus** a structural signal: reply-to redirected to an
  unrelated or freemail address, a link to a free-hosting site, cloud-storage
  links only, a URL shortener, a fresh or blocklisted link domain, brand
  impersonation. A "spam" or "marketing" verdict never counts - the supplier's
  newsletter is whitelisted as it is.
- **The AI keeps checking**, also above Rspamd's reject threshold, which is
  usually exactly the false positive the entry is for. If the AI provider
  fails or the budget runs out, the mail is delivered unless Rspamd itself
  found a virus or a phishing link.
- Whole freemail domains are refused (`gmail.com` would whitelist every Gmail
  account), and so are your own mailcow domains. The list applies to all
  mailboxes and takes effect within a minute, no restart.

Every suspended promise, every entry that matched an unauthenticated sender,
and every delivered mail the AI considered fraud shows up in the daily
contradiction report below. As long as a sender is also on mailcow's own
whitelist, mailcow wins - `ai-filter-whitelist.sh mailcow` lists those
entries, `--import` copies them (mailcow's list stays untouched).

Details: [CONFIGURATION.md](docs/CONFIGURATION.md#sender-whitelist-ai-filter-whitelistsh).

### The contradiction report

Every mistake this filter has had was found the same way: somebody read a log
line, thought it looked odd, and it turned out to be a bug. That is luck as a
method.

The filter knows its own doubtful cases, though - a phishing verdict on a
DMARC-clean sender, a rejection in a category that has never fired before, a
high Rspamd score the AI called legitimate, structural evidence on a mail that
scored negative. Those patterns are exactly where the real false positives were
found. `ai-filter-report.sh` collects them.

```bash
ai-filter-report.sh                       # print the last 24 hours
ai-filter-report.sh -d 7                  # a whole week
ai-filter-report.sh --set-to you@example.com
ai-filter-report.sh --disable             # stop the mail, keep the tool
```

`install.sh` schedules it for weekdays at 08:00. **Nothing to report means no
mail** - silence is the normal state, so there is nothing to tune out.

Mail is injected straight into mailcow's Postfix container, so it needs no
mailbox, no credentials and no SMTP login. Point it at an address on a
*different* server than the one it watches: if delivery breaks, you want the
report about it to still arrive.

## Keeping the ai-checker container up to date

The container is built locally from `php:8-cli`, so mailcow's `update.sh`
never touches it, and a plain `up --build` reuses the cached base image -
it would stay on the PHP and Debian state of the first install forever.

`ai-filter-update-image.sh` runs every Sunday at 03:30 (cron, set up by the
installer) and rebuilds with a fresh base image. `php:8-cli` follows every
8.x release (8.5, 8.6, ...) including patch and Debian security updates; it
deliberately does not follow `php:cli`, which would one day jump to PHP 9
unattended. The switch only happens if the new image proves itself:

1. **Build.** If that fails, the running container stays untouched.
2. **Check before switching:** `pdo_mysql`, `pdo_sqlite`, `curl`, `json`,
   `mbstring` present, and the checker itself starts under the new PHP.
3. **Switch and wait for "healthy".** If it does not get there, the previous
   image is put back (kept as `mailcow-ai-checker:rollback`).

Failures go by mail to the address of `ai-filter-report.sh`; a successful
update stays silent and is only logged.

```bash
ai-filter-update-image.sh            # update now
ai-filter-update-image.sh --status   # PHP version, image age, last runs
```

`ai-filter-healthcheck.sh` warns once the image is older than three weeks.

## Mailcow updates

The filter itself cannot be lost. It lives in
`data/conf/rspamd/plugins.d/ai-content-filter.lua` - untracked by mailcow's
repository, and `update.sh` commits only tracked files and runs no
`git clean`, so nothing in the update touches it.

Placing the file there is not sufficient on its own. Rspamd treats anything
in `plugins.d` as a module and disables any module that has no configuration
section of its own:

```
lua module ai-content-filter is enabled but has not been configured
ai-content-filter disabling unconfigured lua module
```

So the installer also adds a two-line section to
`data/conf/rspamd/rspamd.conf.local`. That file is tracked, but mailcow ships
it as an empty stub for exactly this purpose and does not develop it, so a
merge conflict would require mailcow to start writing to it. That is a much
smaller exposure than the previous arrangement, which appended a loader line
to `rspamd.local.lua` - a nine-hundred-line file mailcow works on
continuously.

If that section is ever lost, the filter goes quiet rather than breaking
loudly, so the health check verifies it explicitly.

A cron health check is still worth having, for the checker container and the
API key rather than for the filter:
```
*/30 * * * * /usr/local/bin/ai-filter-healthcheck.sh > /dev/null 2>&1
```

## Upgrading

```bash
cd mailcow-ai-spam-filtersystem
git pull
sudo ./install.sh --upgrade       # Carries your existing API key over, asks nothing, restarts on its own
```

Use `--upgrade`, not a plain `install.sh`: without it the installer does not
look for your existing API key and will ask for it again.

What the upgrade replaces, and what it leaves alone:

| | |
|---|---|
| Replaced | `ai-mail-checker.php` (your API key is read out first and put back), `router.php`, `Dockerfile`, `ai-content-filter.lua`, the scripts in `/usr/local/bin` |
| Kept | `ai-filter-settings.lua`, `trusted_sender_profiles.json`, `business_context.json`, `brand_domains.txt` (rebuilt only if under 1000 entries), `domain_ranks.sqlite` (rebuilt only if under 500,000 rows), `ai-filter-tlds.map`, `ai-filter-whitelist.map`, `greylisting.conf`, your `groups.conf` and `rspamd.local.lua` entries |
| Offered | `docker-compose.override.yml` - only updated after you confirm, and only if `ai-checker` is the sole service in it. A backup is written either way. If the file defines other services, the installer prints what to merge and changes nothing |

The override matters: it carries the build context that brings `pdo_mysql`
into the container. An install left on an older override keeps running, but
internal-mail detection stays broken because the PHP driver is missing.

## Uninstallation

```bash
sudo ./uninstall.sh
```

## Privacy & GDPR/DSGVO

### What is sent where

For every mail that actually reaches the AI stage, the following is sent to
IONOS (Frankfurt/Berlin):

| Data | Detail |
|---|---|
| Sender | From header, display name, From/Reply-To/Return-Path domains |
| Subject | full |
| Body | visible text only (no markup), 3000 characters taken from start and end |
| Link domains | up to 15 |
| Attachment names | filenames only, never the files |
| Technical signals | Rspamd score, SPF/DKIM/DMARC results, risk/trust flags |

Most mail never gets that far - internal mail, trusted-sender auto-passes and
a decisive Rspamd score all skip the AI call entirely. One exception: mail
from a sender on `ai-filter-whitelist.sh` is sent even when Rspamd's score is
above the reject threshold, so the AI can check it for a hijacked account.

**Outgoing mail from your own authenticated users is never analysed** and
never reaches the AI provider.

While a **second opinion** is switched on (`ai-filter-model.sh --second`), the
same data also goes to that second provider - for mail the first model has
just judged, not for cache hits or local decisions. Until it is picked up, the
job (mail context included) waits in `data/logs/ai-checker/second-opinion/`
(root, `0600`) for about a minute; it is deleted once processed, after six
hours at the latest, and immediately on `--second off`.

### Logging

- Logging is **pseudonymised, not anonymised**: `and***@example.com` keeps the
  full domain and stays personal data under GDPR.
- **Subject lines are logged by default** (`LOG_SUBJECT`). Without them a log
  line cannot be judged - "spam, +6.84, from some Hotmail address" tells nobody
  whether the verdict was right, and reviewing verdicts is how this filter gets
  corrected. Set `LOG_SUBJECT` to `false` if you would rather not.
- **Body excerpts are not logged** (`LOG_MAIL_CONTENT`, default `false`). A body
  says far more about the content than a subject line does, and it is not needed
  to check a verdict. Turn it on for temporary debugging only.
- Log files are created `0600`, the log directory `0700`.
- **30-day retention** via logrotate.
- Note what this means: a log entry outlives the recipient deleting the mail,
  and it travels into your backups. For your Art. 30 record: purpose is quality
  assurance of the spam filter, retention 30 days, access root only.

### What you still have to do

This project cannot make you compliant on its own. As the controller you need:

- an **AVV/DPA with IONOS** (they offer one - it has to be actually concluded)
- an entry in your **records of processing activities** (Art. 30)
- a mention in your **privacy policy** - note that senders are affected too,
  and they never consented
- a documented **legitimate interest assessment** (Art. 6 (1) f)
- for employee mailboxes: check **works council** involvement and whether
  private use of the mailbox is allowed
- consider that mail from e.g. pharmacies can contain **Art. 9 data**, for
  which legitimate interest is not a sufficient basis

Verify IONOS' current terms yourself regarding training use of submitted data -
do not rely on this README for that.

## Cost Estimate

**Typical setup (1000 emails/day):**
- Most emails skip the AI call entirely: decisive Rspamd score, internal mail, or a trusted-sender auto-pass
- Only ambiguous mail reaches the AI
- Monthly cost: ~EUR 5-10 (after free period)

Default budget limit: EUR 50/month (~147,000 API calls)

## Documentation

- [Configuration Guide](docs/CONFIGURATION.md)
- [Architecture](docs/ARCHITECTURE.md)
- [Troubleshooting](docs/TROUBLESHOOTING.md)

## License

MIT License - see [LICENSE](LICENSE)

## Credits

- Built for [Mailcow](https://mailcow.email/)
- Powered by [IONOS AI Model Hub](https://cloud.ionos.com/managed/ai-model-hub)
