# Configuration Guide

There is no `config.ini` in v3. Configuration is split across two files:

1. **`/opt/mailcow-dockerized/data/ai-checker/ai-mail-checker.php`** - API key, budget, scoring caps (PHP constants near the top of the file)
2. **`/opt/mailcow-dockerized/data/conf/rspamd/lua/ai-filter-settings.lua`** - when the AI gets called at all, log-only mode, senders that skip the AI call

Plus an optional **`trusted_sender_profiles.json`** for your own trusted senders,
and **`ai-filter-whitelist.map`** next to the settings for senders that are
always delivered - managed with `ai-filter-whitelist.sh`, see
[Sender whitelist](#sender-whitelist-ai-filter-whitelistsh).

After changes to the PHP file, restart the container:
```bash
docker compose restart ai-checker
```

After changes to the Lua settings or filter, restart Rspamd:
```bash
docker compose restart rspamd-mailcow
```

## Brand impersonation: three paths

A rejection needs structural evidence that does not come from the model.
Brand impersonation supplies it in three ways:

**The hand-curated list** (`getImpersonationBrands()`). For well-known brands
it maps the name to the domains that brand legitimately sends from. A claim
in the display name that does not match one of them scores 6.0 (typosquat) or
7.0 (foreign domain). Matching requires that no letter sits directly before or
after the brand name, so `ing` does not fire on "Marketing" or "Holding".

Free mailbox domains deliberately do **not** belong on this list. Anyone can
register at `outlook.com` and set their display name to "Microsoft".

Federated brand names - `sparkasse`, `volksbank`, `sparda` - are deliberately
**absent**. These are not single companies but shared names carried by 300+
legally independent banks, each with its own domain; a match against one
"real" domain is structurally wrong and rejects every other genuine one. This
followed an incident on 02.09.: `vvrb.de` (Vereinigte Volksbank Raiffeisenbank
eG, a real bank, DMARC-passing) was scored as a typosquat of "volksbank" and
rejected with +16. For these names only the weaker word-match path below
applies - it cannot reject on its own.

**The generated list** (`knownBrandDomains()` / `claimedBrandIsKnownDomain()`).
A separate, much larger list - several thousand brand-name-to-domain pairs
generated locally from the [Majestic Million](https://majestic.com/reports/majestic-million)
(CC BY 3.0, commercial use permitted with attribution) via `ai-filter-brands.sh`.
It catches the model's own `claimed_brand` text against a domain that has
nothing to do with it, for brands too numerous or regional to hand-curate
(Hetzner was an example that was missing from the hand-curated list until this
path caught it). Generated locally, **not shipped in the repo** - only the
generator script is, avoiding any redistribution obligation. See the
[README](../README.md#brand-domain-list-fishy-tlds-greylisting) for how to
build and refresh it. Produces evidence `brand-claim-vs-known-domain`, or
`brand-linked-not-sender` if the real brand domain is linked in the mail body
while the sender is someone else entirely.

A brand token may map to more than one independent domain. The generator
selects candidate names from the configured Top-N range, then scans the full
Majestic Million for same-name domains. Thus `expert.ru` no longer hides the
lower-ranked `expert.de`; both are accepted as related domains, while a third,
unrelated sender claiming "expert" still produces the same evidence. Rebuild
the generated file once after upgrading this logic (`ai-filter-brands.sh`).

**The list-free path** (`claimedBrandMismatch()`). The model returns
`claimed_brand` - who the mail claims to be from. Code, not the model, then
checks whether that name appears as a label of the sender's organisational
domain. Neither list can hold every regional bank or small brand; this path
covers the rest, at the cost of being weak evidence only (see below).

Strong authentication does not by itself suppress this path: it proves that
the sender controls its own domain, not that the domain belongs to the claimed
brand. The finding remains weak evidence and cannot reject on its own. Known
delegated-platform topologies are removed before this comparison; authenticated
list mail also closes the model-only reject path separately.

Matching is word-based, not label equality: companies are rarely named after
their domain. "Albana Hotel & Suites Silvaplana" sends from `hotelalbana.ch`,
and `albana` is what ties the two together. Filler words (`hotel`, `gmbh`,
`group`, `deutschland`, ...) are dropped first so they cannot carry a match.

The known limit: a lookalike domain that contains the brand name escapes this
path - `sparkasse-tan.info` claiming "Sparkasse" is suppressed here. That is
deliberate, because the strict alternative rejected real mail, and the list
path catches those cases anyway. Only an *unlisted* brand with a lookalike
domain slips through both, and there the AI still scores it - it just is not
rejected automatically.

The three paths never stack: if the hand-curated list already matched, the
generated and list-free paths stay quiet; if the generated path matched, the
list-free path stays quiet. One brand/domain contradiction therefore cannot
pose as two independent pieces of evidence.

`claimed_brand` is written to `stats.log`, and a hit shows up as evidence
`brand-claim-mismatch`:

```bash
ai-filter-log.sh -R
jq -r 'select(.evidence|index("brand-claim-mismatch"))|[.from,.claimed_brand]|@tsv' \
  /opt/mailcow-dockerized/data/logs/ai-checker/stats.log
```

## Evidence: strong and weak

A rejection needs structural evidence, but not every kind carries the same
weight. `strongEvidence()` recognizes these classes as able to justify one on
their own (minus anything currently on probation, see below):

| Strong evidence class | Rests on |
|---|---|
| `brand-impersonation` | the hand-curated brand list, with the brand's real domains. A lone `foreign-domain` hit from a strongly authenticated Top-100,000 sender is still junked but needs a second strong signal before SMTP rejection; typosquats stay fully sharp |
| `url-on-blocklist` | external reputation data (Spamhaus, SURBL, URIBL, ...) |
| `sender-on-blocklist` | the same kind of source, but address-exact: the **sender address itself** is listed (MSBL EBL). Works where domain reputation says nothing - `outlook.com` tells you nothing, the address does. **On probation** |
| `dangerous-attachment` | an executable attachment |
| `hijacked-reply-to` | the reply is meant to go to a stranger's freemail account, from a non-freemail sender |
| `operator-reject-rule` | the operator wrote a reject rule for this recipient and the model confirms the mail matches it. Lifts the category lock; the only config that rejects |
| `reply-to-unrelated-domain` | same pattern, but the reply mailbox sits at a provider the freemail detection doesn't know. Requires DMARC pass, a non-freemail sender, no list headers, and a Reply-To domain unrelated to the sender's. **On probation** |
| `fake-thread-self-ref` | the narrow case of the claim below: the thread header points only at the **sender's own** domain (registrable domain) - cold outreach replying to its own earlier mail that never reached us. Not raised for a reply-all in a distribution list. Strong; still needs a rejectable category |
| `fake-thread-foreign-ref` | the thread header *is* there, but points at no Message-ID of ours and not at the sender's own domain either. **On probation again since 19.10.**: on 13./14.10. three reply-all answers in a club distribution list were rejected - the circular came from a third party, so every reply legitimately referenced a foreign Message-ID, and the model called three of ten replies `spam`. The category safeguard did not hold. A reply with at least `GROUP_THREAD_MIN_RECIPIENTS` (3) visible To/Cc addresses besides the sender counts as a group reply and raises neither this nor the self-ref class - not even as a hint to the model |
| `role-name-on-freemail` | a claimed role ("Support Service") sent from a freemail address |
| `free-hosting-link` | a link to a free website-builder/blog platform (blogspot, glitch.me, ...) |
| `rspamd-concurs` | Rspamd's own score is already at or above `RSPAMD_CONCUR_SCORE` (10) - a fully independent second source agreeing. **Not enough on its own against an established list sender** (see below) |
| `fabricated-ticket` | an invented case/ticket number with no real prior thread |
| `brand-linked-not-sender` | the mail links a real brand's domain, but the sender is unrelated to it. Exempt for brand newsletters sent through an ESP (list headers + strong auth) - but since 02.10. **not** when the mail links through a shortener (t.co, bit.ly, ...) or Rspamd flags its links. On 02.10. a Hetzner "Trusted Device" phish from a hijacked small-business mailbox set List-Unsubscribe and passed DMARC; the exemption silenced both brand classes and the mail only reached junk. A genuine brand newsletter links directly. Same rule for `brand-claim-vs-known-domain` |
| `brand-claim-vs-known-domain` | the model's claimed brand matches a domain in the generated Majestic-Million brand list, and the sender doesn't |

Everything not in that table is **weak**: it feeds the score and the prompt,
but cannot carry a rejection on its own. `fake-thread` is a weak hint:
missing thread headers do not prove a fabricated conversation.
`url-shortener` is another weak hint, and
since 16.09. it covers more than the classic shorteners:

- `search.app` and `share.google` as sender domains
- `google.*/share.google?q=...` matched on the **full URL**, because the domain
  of such a link is plain `google.com` - no domain list can ever catch it

That was the one thing every mail of a hotel-impersonation campaign had in
common while its pretexts kept changing (room bookings, then guest complaints
with an alleged video). Deliberately narrow: `google.com/url?` is *not*
matched, it appears in masses of harmless forwarded mail. The flag also blocks
the trusted-sender auto-pass, same as a dangerous attachment does.

New evidence classes are added on **probation**: `probationEvidence()` lists
classes that still count toward the score and the contradiction report but
cannot carry a rejection by themselves until proven in production. The four
classes added between 26.08. and 28.08. (`hijacked-reply-to`, `fake-thread`,
`role-name-on-freemail`, `fabricated-ticket`, plus the brand-list additions)
went live on 30.08. after running without a false positive. Currently on
probation: `reply-to-unrelated-domain` (since 11.09.) - there are legitimate
reasons for an off-domain reply route (ticket systems on a vendor domain,
external consultants, deliberately redirected replies), and one real hit is
not a basis for an irreversible rejection - `sender-on-blocklist` (since
16.09.), for the same reason: address-exact lists are reliable, but only one
case has been seen so far, which is not a data basis.
`fake-thread-foreign-ref` was on probation from 16.09. to 25.09., armed
after hitting only cold outreach from freemail mailboxes, and put back on
probation on 19.10. after three false rejects from a distribution-list thread;
the narrow self-reference case lives on as the armed `fake-thread-self-ref`. Watch the report group "Beleg auf
Bewaehrung hat gefeuert" and arm it by deleting the line once it has proven
itself. Re-adding a name to `probationEvidence()` puts it back on probation -
a one-line change either way.

A mail that is **verifiably from** one of the listed brands is not rejected on
evidence grounds, whatever it links to - an operator reject rule still
reaches it (see [Reject-Regel](#reject-regel-abweisen---die-einzige-konfiguration-die-abweist)). The brand list already holds each brand's real
sending domains; if a DMARC-authenticated From matches one, the sender *is*
that brand and the question of impersonation does not arise.

That guard exists because a genuine Google account mail was rejected on
21.08. It linked `myaccount.google.com`, `store.google.com`, `g.co` and
`c.gle` - all Google - and Google's own URL shortener is on a phishing
blocklist because phishers abuse it. The evidence was technically correct and
the conclusion still wrong. A forged sender cannot use this door: without
DMARC passing for the brand's real domain, auth strength is never `strong`.

A DMARC-verified brand match (`verified-brand:X` in the model's trust flags,
computed before the prompt is built, not after) also weakens the profile
alignment check: social-media footer links (Facebook, LinkedIn, Instagram,
Twitter/X, YouTube, ...) no longer count as a domain mismatch. A real PayPal
receipt was misjudged as phishing on 25.08. for exactly this reason - the only
"foreign" link was the Facebook icon in the footer, and the fact that the
domain was verifiably PayPal's own was computed but never reached the model,
since it was only used after the API call, purely to gate rejection.

`hijacked-reply-to` exists because advance-fee fraud had no structural signal
at all: no links, no claimed brand, no attachment. The clearest class of junk
was therefore the one class that could never be rejected, since trusting the
model's category alone is the one thing this filter does not do.

The signal is in the headers. The attacker sends through the real, compromised
account - so authentication and reputation are clean - but wants the reply for
himself, on a freemail address that does not belong to the sender's domain. A
university or a company practically never does that. It is deliberately **not**
coupled to weak authentication: with this kind of fraud the authentication is
precisely what looks fine. A freemail sender replying to freemail does not
count.

The rest are hints. They still appear in `stats.log`, and they still inform the
model, but they cannot carry a rejection alone: `brand-claim-mismatch`,
`url-shortener`, `cloud-storage-only-links`, `reply-to-freemail-swap`,
`undisclosed-recipient` (no visible recipient in the `To:` header - common in
legitimate BCC mailouts too, so deliberately never strong on its own).

`undisclosed-recipient` knows three shapes: an empty `To:`, RFC 5322's
`undisclosed-recipients:;` group formula, and - since 16.09. - a `To:` that
holds **only the sender's own address**, with the real recipients in BCC. On
15.09. both mails that the recipient's own mail client had flagged as spam
carried exactly that header, while our check saw a populated `To:` and stayed
silent. The third shape only counts when the recipient's own address appears
in neither `To:` nor `Cc:` - otherwise it would catch every mail where someone
copies themselves.

That split comes from production. `brand-claim-mismatch` fired three times and
was wrong all three: a cruise line (`Scenic Eclipse` from `mail.scenic.eu`), a
German school in Spain (`Deutsche Schule Malaga` from `dinantia.email`) and a
New Zealand survey firm (`Latitude Surveying Ltd` from `lats.co.nz` - their own
initials). Companies are not named after their domains, and no amount of string
matching fixes that. As corroboration the signal is useful; as the sole reason
to bounce a mail it is not.

## Two paths to the reject threshold

`AI_MAY_REJECT` still gates whether either path is armed. Both additionally
require: no matched trusted-sender profile, no verified-brand sender, and
`!partOfRealConversation($mail)` - the mail is not a reply to something we
actually sent (Rspamd's `REPLY` symbol) - and `!claimsOwnThread($mail)`: its
`In-Reply-To`/`References` do not name one of our domains either.

The two are deliberately separate since 12.11. Until then a Message-ID
whose domain was one of ours counted as a proven conversation, on the
assumption that an attacker would have to know a real Message-ID. Only the
part after the `@` was ever compared, and the recipient's domain is known to
anyone who writes to them: `In-Reply-To: <x@your-domain>` switched off both
reject paths *and* the junk floor. The claim still blocks a reject (the
replies module forgets after 30 days, and a late genuine reply looks the
same), but the junk floor and the local fail-open classification now ignore
it. `claimed_thread` in `stats.log` records it.

Rspamd's `KNOWN_SENDER` symbol used to count as such a conversation too, and
stopped doing so on 16.09. On 15.09. cold outreach arrived from a freemail
address that Rspamd had listed as a known spam source (`MSBL_EBL`, 7.50),
scoring 12.98 with undisclosed recipients and 90% model confidence. Every
condition for a rejection held except this one. The same symbol had also
handed the address a `-1.00` discount on Rspamd's score, so a blocklisted
sender was favoured twice over for being "known". `KNOWN_SENDER` only keeps
books on **freemail** senders - exactly where the address is disposable - so
"seen before" is not a statement of trust. It remains a trust flag in the
prompt; it just no longer closes the reject paths.

**The evidence path** (`$rejectEligible`). The category must allow rejection
at all (`policy['may_reject']`, i.e. one of `clickbait`/`spam`/`pharma`/
`phishing`/`fraud` - or a protected category broken open by the override
below), `confidence >= 0.80`, and `strongEvidence()` non-empty.

**The AI-confident path** (`$confidentReject`, added after a case on 29.08.:
blood-sugar spam scored 7.53 by Rspamd, 90% model confidence, zero structural
evidence - and the category cap made a reject arithmetically impossible even
though both sides agreed it was junk). Fires only when the evidence path
didn't: `confidence >= AI_CONFIDENT_CONFIDENCE` (0.90) and the model's own
un-capped score (`$modelScore`, before `MAX_PHISHING_POINTS` clips it) is at
least `AI_CONFIDENT_SCORE` (7.0). This is **not** the AI rejecting alone: its
own contribution stays capped at `MAX_PHISHING_POINTS` (10), well under
`AI_CONFIDENT_TOTAL` (15.5), so Rspamd has to independently contribute the
remaining ~5.5+ points for the total to actually cross `REJECT_THRESHOLD`
(15). If Rspamd's own score is too low, the total never gets there and the
mail is not rejected - the AI-confident path still needs Rspamd's agreement,
just not in the form of one specific structural signal.

The **evidence path** works differently and deliberately so: since 17.09. its
floor targets the total, not the AI's own share, so it carries a mail over the
threshold even from a negative Rspamd score. That is the point - a cleanly
authenticated role break or operator-rule hit from a real domain is
unremarkable to Rspamd, and the independent second source there is the
structural evidence itself, not Rspamd's number.

**Category override** (`$categoryOverride`). A protected category
(`legitimate`/`transactional`/`personal`, `may_reject = false`) can still be
broken open by the evidence path, but only when `brand-impersonation` is
present *and* a second, independent strong-evidence class also fired. A
single brand-list match is not enough on its own for a protected category -
this followed "AW: Handyvertrag..." from `4g-vodafone.de` being waved through
as `personal` on 25.08. despite `brand-impersonation` **and**
`url-on-blocklist` both firing.

**The junk floor** (`JUNK_FLOOR`, 8.0). Independent of both reject paths:
whenever the category may be rejected, confidence is >= 0.80, and there is no
trust signal, the total is guaranteed to clear the junk threshold even if
Rspamd's own score is negative - a confident AI verdict cannot be diluted
below the junk line by Rspamd credit for clean infrastructure (SPF/DKIM,
List-Unsubscribe, an aged domain). Unlike the reject paths this needs **no**
structural evidence - a wrong junk classification just means recoverable mail
in the spam folder, not a lost mail, so the model's word alone is enough here.

Since 16.09. the junk floor also covers `marketing` when the mail carries
**no** `List-Unsubscribe` and no `List-Id` - unsolicited bulk advertising with
no way out. Note what this does *not* cover: cold outreach sent through a
professional bulk service has a perfectly working unsubscribe link. That case
is kept out of `marketing` by the prompt instead - see below - and stays
`spam`, which the floor covers anyway. On 15.09. a cold-outreach mail stayed in the inbox at 5.63 because
`marketing` has `may_reject = false` and was therefore exempt from the floor
as well, even though the model had identified it as advertising at 90%
confidence. A newsletter with a working unsubscribe address is explicitly
excluded: it belongs to the recipient, not to us, and since 16.09. the prompt
deliberately sorts exactly that kind of mail into `marketing` so it does *not*
end up in junk. Nothing becomes rejectable by this - `may_reject` stays
`false`, this is only about the folder.

Since 18.10. an **established sender** is exempt from this `marketing` floor
as well: exact sender domain in the Majestic list at global rank ≤ 100,000
(`ESTABLISHED_DOMAIN_REJECT_GUARD_RANK`) plus strong authentication - the same
yardstick the prompt uses for "advertising from an established company is not
spam". On 16.10. an insurer's "new message in your online mailbox" portal
notification landed in junk: the model gave it 0 points itself but picked
`marketing` at exactly 0.80, and a portal notification never has an
unsubscribe link. Cold outreach comes from domains that are not in that list,
so it keeps the floor. The exemption only affects `marketing` without list
headers; `spam`, `phishing` etc. are unaffected.

**`marketing` vs. cold outreach - the line that is easy to blur.** On 16.09.
a prompt paragraph meant to rescue retailer newsletters said that a
`List-Unsubscribe` header plus strong auth plus links to the sender's own
domain makes a mail `marketing` rather than `spam`. That contradicted both the
definition of `marketing` (which requires an existing or plausible business
relationship) and the cold-outreach section forty lines below (which states
that a working unsubscribe link only proves the sender is bulk-capable).
Professional cold outreach satisfies every one of those conditions, so it
would have been reclassified from `spam` to `marketing` - a category no
evidence path reaches (only an operator reject rule does) and which, with list
headers present, is exempt from the junk floor as well. The entire batch of cold outreach analysed on 15.09. would have
landed in the inbox. Corrected on 17.09.: a *missing* proof of subscription is
no longer a reason for `spam` on its own, but the relationship still decides.
The usable distinction is what is being sold - a retailer sells the recipient
a **product** they could plausibly buy; cold outreach offers a **service for
the recipient's business** with no relationship behind it.

**Advertising from an established company is not spam** (since 21.09.). The
second half of that distinction was still missing: the prompt had no way to
settle the subscription question at all, so a genuine retailer newsletter
with no "you signed up" line kept coming out as `spam`. It is now settled at
the *sender* rather than in the mail. A well-ranked sending domain (Majestic,
roughly the global top 100.000 or a good rank in its TLD) plus `auth:strong`
or `auth:medium` plus links confined to that domain and its ESP means
`newsletter` or `marketing`, never `spam` - no proof of subscription needed.

The reasoning is legal, not technical: unsolicited commercial mail is
unlawful in Germany without consent (§7 UWG), and for a company that spent
years building that domain a violation costs more than the campaign earns.
So consent is assumed rather than checked. Cold outreach is unaffected
because its sender is either not established at all, or is selling a service
for the recipient's business rather than a product - both already stated in
the cold-outreach section.

This decides the **category only**. A blocklisted link, a demand for
credentials or payment, or a disguised link target still makes it `phishing`
- the marketing accounts of large brands do get hijacked. And the rank is
what carries it: `verifiedBrandSender()` runs against a hand-curated list of
roughly 25 brands (PayPal, Amazon, DHL, o2, ...), so `verified-brand` will
never fire for an ordinary retailer. The Majestic rank reaches every mail,
via `senderRankLine()` in `buildUserPrompt()`.

`sender_global_rank` in `stats.log` is **not** the same thing: it is only
looked up when brand impersonation was suspected, to save an SQLite query per
mail. The prompt always gets the rank line regardless.

**Transactional consistency guard** (`transactionalGuardKind()`). A model
can change its category even at `temperature: 0`. On 19.09. the same
Alfahosting new-device notice, with the same sender, subject, URL domain,
authentication and Rspamd score, was first classified `transactional` with
`-0.96` and then `spam` with `+5.10`. The second result moved the total from
5.75 to 10.85.

The guard recognises a deliberately small set of billing, account-security
and delegated order subjects and always requires strong authentication, no
list headers, no model red flags or prompt injection, no structural evidence
or URL/sender reputation warning, no explicit cold-outreach wording, and only
safe attachment types. The normal billing and account-security branches also
require a claimed identity matching the sender domain and no link outside the
sender's registrable domain (apart from shared static assets and social footer
icons). The PTCloud order branch instead requires the separately verified
platform topology and a claimed pharmacy matching its sole external merchant
domain. Attachments, if present, are restricted to PDF, XML, TXT and CSV;
macro documents and unknown formats stay fully scoreable. `fraud`,
`pharma`, `clickbait` and unknown model categories are
never protected. A `phishing` verdict is eligible only for an account-security
code whose claimed brand and authenticated sender have an explicitly known
brand or group relationship (for example o2 from `telefonica.com`); a generic
invoice subject can never override phishing. A hit disables the junk floor
and caps only the positive AI contribution at
`TRANSACTIONAL_GUARD_MAX_TOTAL` (7.99).
Rspamd's own value is not lowered; if Rspamd alone is already at 8, the mail
stays in junk. This is therefore not a sender whitelist and gives ordinary
newsletters no allowance. The log records `billing`, `account-security` or `order` in
`transactional_guard`, and the daily report lists every activation so an
over-broad pattern becomes visible.

**Delegated sender platforms** (`delegatedSenderPlatform()`). Some services
send *on behalf of* another company, so a different From domain, claimed
organisation and Reply-To are the intended topology rather than fraud.
Currently three narrow profiles exist: strongly authenticated, list-free
Lexware invoice mail from `belege.lexware.de` with invoice-like subjects and
only Lexware-family links; strongly authenticated Shopify list mail from
`g.shopifyemail.com` with list headers and at least one merchant link; and
PTCloud mail limited to list-free pharmacy pre-orders with an order number,
exactly one external pharmacy domain and a claimed pharmacy name that matches
that domain.

This is deliberately not a whitelist. A platform match by itself grants no
trust flag, changes neither category nor score, does not disable the junk
floor, and cannot cause an auto-pass. It only suppresses the logically
inapplicable generic brand mismatch (and, for Lexware, the unrelated Reply-To
finding). The stricter PTCloud order match may additionally qualify for the
transactional guard described above; that guard only caps the positive AI
contribution and never lowers Rspamd's own score. A URL/sender
reputation warning, shortener, dangerous attachment, missing authentication,
foreign Lexware link, or missing Shopify list structure disables the profile.
Every match is logged as `delegated_sender` and appears in the daily report.

Only one brand-relationship path may emit evidence for the same contradiction.
If `brand-linked-not-sender` or `brand-claim-vs-known-domain` fired, the weaker
`brand-claim-mismatch` is suppressed; these are derivations of the same model
claim, not independent evidence.

**Authenticated list mail closes the AI-confident path**
(`authenticatedListMail()`, since 16.09.). When a mail carries a
`List-Unsubscribe` header, `auth_strength` is `strong`, and `evidence` is
completely empty, `$confidentReject` cannot fire. On 15.09. a retailer's
newsletter - working unsubscribe address, DKIM/DMARC clean, links only to its
own domain and its ESP - sat on the `ai-confident` path at 0.96 confidence and
a model score of 8.06. The only reason it was not rejected is that Rspamd
scored it `-4.31`; at a Rspamd score of roughly `+5.5` the same mail would
have been thrown away. A sender who ships a working unsubscribe address and is
certified by DKIM/DMARC is reachable and identifiable, which is never the case
for an irreversible rejection on a model verdict alone. Sorting is untouched -
the junk floor still applies, and the evidence path can still reject the mail
if some structural class does fire.

`reject_path` in `stats.log`/`errors.log` records which path fired:
`evidence`, `ai-confident`, or empty if the mail never qualified at all.
`reject_eligible` is `$rejectEligible || $confidentReject` - whether the mail
was *allowed* to try for the threshold, not whether the total actually
reached it. `model_score` is the model-derived score before floors and caps.
`ai_score_raw` is the score immediately before the final category/guard
ceiling, so it can already contain the reject or junk floor. The distinction
matters when a negative Rspamd value makes the floor look like an unusually
large AI verdict.

## Recipient context (business_context.json)

The filter used to judge every mail without knowing who it was addressed to.
That gap is what one campaign lives on: an enquiry that would be perfectly
ordinary for a hotel is nonsense at a software company - but nothing in the
headers says which of the two you are.

`ai-filter-context.sh` closes it. For each of your own mailcow domains it
fetches the website, follows only links that actually appear on the page (same
domain, nothing guessed - `/impressum`, `/ueber-uns` and similar are preferred
*when linked*), and has the model summarise the business in one sentence:

```json
{
  "domains": {
    "example.de": {
      "art": "firma",
      "beschreibung": "Softwareentwicklung und IT-Beratung; kein Beherbergungs- oder Gastgewerbe.",
      "quelle": "https://example.de/",
      "notiz": "",
      "geprueft": "2026-09-05",
      "manuell": false
    }
  }
}
```

`art` is one of:

| Wert | Bedeutung | Wirkung |
|---|---|---|
| `firma` | Website ausgewertet | `beschreibung` geht in jeden Prompt |
| `privat` | keine erreichbare Website | ebenfalls eine Aussage - ein privater Anschluss bietet keine Leistungen an |
| `unbekannt` | Seite erreichbar, aber nicht auswertbar (JS-only, Platzhalter), oder API-Fehler | **kein** Kontext im Prompt, der Filter verhält sich wie vorher |

`unbekannt` ist Absicht: Eine erfundene Beschreibung wäre schlimmer als gar
keine, weil sie das Modell in beide Richtungen in die Irre führen kann.

**Ergebnis einmal durchsehen.** Das Modell sieht nur eine Website und kann
danebenliegen. Zum Korrigieren die `beschreibung` anpassen und
`"manuell": true` setzen - dann rührt kein weiterer Lauf den Eintrag an.
`install.sh` startet das Skript einmalig und legt einen wöchentlichen Cron an
(sonntags 05:00, nur neue Domains); fehlende Einträge meldet zusätzlich der
Widerspruchs-Report.

### Die Rolle entscheidet, nicht das Thema

Das ist der Punkt, an dem dieses Signal nützlich oder gefährlich wird:

| Mail an eine Softwarefirma | Signal? |
|---|---|
| "Bitte bestätigen Sie meine Zimmerbuchung bei Ihnen" | **ja** - wir sollen etwas anbieten, das wir nicht anbieten |
| "Ihre Hotelbuchung in Wien ist bestätigt" | **nein** - eingekaufte Leistung, ein Mitarbeiter war auf Dienstreise |

Beide sind thematisch "Hotel". Nur die erste ist ein Rollenbruch. Eine Regel
"Thema passt nicht zum Betrieb → verdächtig" würde jede Hotelbestätigung,
jedes Flugticket und jede branchenfremde Rechnung anzünden - also genau die
Transaktionsmail, hinter der niemand sitzt, der einen Bounce bemerkt. Der
Systemprompt formuliert die Unterscheidung deshalb ausdrücklich, samt
Ausnahmen für Post, die an jeden Betrieb gehen kann: Bewerbungen, Presse- und
Lieferantenanfragen, Rechnungen, Behördenpost, Einladungen.

**Diese Ausnahmen gelten seit 17.09. der Gattung, nicht dem Inhalt.** Vorher
stand dort schlicht „nicht anwenden auf Bewerbungen" - und am 16.09. kam eine
Bewerbung als Kellner, Wintersaison, möglichst mit Personalzimmer, an eine
Firma, die kein Gastgewerbe betreibt. Der Empfänger-Kontext lag dem Modell
wörtlich vor („kein Beherbergungs- oder Gastgewerbe"), der Rollenbruch-Test
hätte gegriffen - und die Ausnahme hat ihn abgeschaltet. Ergebnis: `personal`,
Confidence 0.95, Ham-Bonus −2.57, Posteingang. Das Modell hat unsere Anweisung
korrekt befolgt.

Die Prüffrage lautet jetzt: **Würde der Absender diese Mail wortgleich so
schreiben, wenn er wüsste, was der Empfänger tatsächlich tut?**

| Bewerbung an eine Filmproduktion | Rollenbruch? |
|---|---|
| "Bewerbung als Kellner in Ihrem Haus, Wintersaison, Personalzimmer" | **ja** - die Stelle gibt es dort nicht |
| "Initiativbewerbung, ich suche eine Stelle im Medienbereich" | **nein** - setzt nichts voraus |

Dasselbe für die übrigen Gattungen: eine Rechnung über eine Leistung, die der
Empfänger nie bezogen haben kann, ist ein Rollenbruch; eine gewöhnliche
Rechnung ist keiner.

Ein Rollenbruch allein ist `spam`. Kommt ein Link, ein Anhang oder eine
Handlungsaufforderung dazu, ist es `phishing`/`fraud` mit hoher Confidence.

### Betreiber-Hinweis (`hinweise` / `adressen`)

`beschreibung` sagt, was ein Betrieb **tut** - daraus muss das Modell erst
ableiten, was er folglich nie bekommt. Manches ist so gar nicht ableitbar:
dass Rechnungen ausschließlich von einem bestimmten Anbieter kommen, dass die
alte Domain stillgelegt ist, dass der Vermieter privat schreibt. Das weiß nur
der Betreiber. Dafür gibt es zwei optionale Freitextfelder:

```json
"example.de": {
  "art": "firma",
  "beschreibung": "Softwareentwicklung und IT-Beratung; kein Beherbergungs- oder Gastgewerbe.",
  "hinweise": "Wir versenden keine Ware - Paketbenachrichtigungen sind bei uns immer gefaelscht.",
  "adressen": {
    "buchhaltung@example.de": "Hier sind Rechnungen und Zahlungsavise normal, auch von unbekannten Absendern."
  }
}
```

Gesetzt wird das nicht von Hand, sondern über das Skript - Ziel ist eine
Domain **oder** eine einzelne Adresse, erkannt am `@`:

```bash
ai-filter-context.sh --hint example.de "Wir versenden keine Ware - Paketbenachrichtigungen sind bei uns immer gefaelscht."
ai-filter-context.sh --hint buchhaltung@example.de "Rechnungen und Zahlungsavise sind hier normal."
ai-filter-context.sh --hint buchhaltung@example.de ""    # löschen
ai-filter-context.sh --hints                             # alle Hinweise anzeigen
```

Ist für die Domain noch kein Eintrag da, legt das Skript einen Grundeintrag
an - der Hinweis wirkt also auch, bevor die Website ausgewertet wurde.
`--status` markiert Domains mit Hinweis zusätzlich mit `(+Hinweis)`.

Bewusst Freitext und kein Schema: Der Raum solcher Aussagen ist offen, und
offene Räume beschreibt man in Sprache. Der Text kommt aus einer Datei, die
nur `root` schreiben kann - anders als der Mailinhalt ist er vertrauenswürdig,
und der Systemprompt sagt dem Modell das auch.

**Beide Ebenen gehen zusammen ins Prompt**, die Adresse als vorrangig
gekennzeichnet. Sie ersetzt die Domain-Angabe nicht, denn Prosa lässt sich
nicht verrechnen - auflösen muss das Modell. Genau dafür ist die Aufteilung
da: „keine Rechnungen" stimmt für die Domain und ist für `buchhaltung@` genau
falsch.

**Der Hinweis kann nichts abweisen.** Liegt für einen Empfänger einer vor,
bleibt der `ai-confident`-Reject-Pfad für diese Mail zu. Der Hinweis macht das
Modell gezielt sicherer - das ist sein Zweck -, und dieselbe erhöhte
Sicherheit darf nicht zugleich die Ablehnung tragen, sonst verwirft ein Satz
aus einer Konfigurationsdatei Post ohne zweite Quelle. Und solche Sätze sind
schnell zu weit formuliert: „Zimmerbuchungen sind bei uns immer Betrug" trifft
auch die Bestätigung der eigenen Dienstreise. Einsortieren darf der Hinweis
voll, verwerfen nicht - Rejects über strukturelle Belege bleiben unberührt.

**Sichtbarkeit statt Testbarkeit.** Freitext lässt sich nicht per Fixture
absichern. Der Ersatz: `business_hint` steht im Stats-Log, und der Report hat
die Gruppe „Durch Betreiber-Hinweis beeinflusst" (Hinweis gesetzt und Mail
belastet). Sammelt ein Satz mehr ein als gedacht, sieht man es dort und
korrigiert einen Satz statt Code.

Der wöchentliche Cron läuft ohnehin nur über neue Domains und rührt bestehende
Einträge nicht an. Ein Handlauf mit `--refresh` ersetzt den Eintrag zwar neu,
schreibt die von der Website ermittelten Felder aber per `+=` hinein - `hinweise`
und `adressen` bleiben erhalten.

### Reject-Regel (`abweisen`) - die einzige Konfiguration, die abweist

Ein Hinweis sortiert ein. Wenn eine ganze Gattung Post grundsätzlich
unerwünscht ist, braucht es mehr - dafür gibt es die Reject-Regel:

```bash
ai-filter-context.sh --reject-hint example.de \
  "Wir sind kein Hotel oder Beherbergungsbetrieb. Alle Anfragen, die darauf abzielen, sind abzuweisen."

ai-filter-context.sh --reject-hints                  # anzeigen
ai-filter-context.sh --reject-hint example.de ""     # löschen
```

Geht wie der Hinweis auch pro Adresse. Gespeichert als `abweisen` im
Domain-Eintrag bzw. im Adress-Objekt.

**Wie es wirkt:** Die Regel geht als eigene Zeile ins Prompt. Das Modell
beantwortet dazu nur eine enge Frage - passt diese Mail auf das beschriebene
Muster? - und liefert `reject_rule_match`. Trifft das zu **und** liegt die
Confidence bei mindestens 0.80 **und** ist tatsächlich eine Regel hinterlegt,
zählt das als Beleg `operator-reject-rule`, hebt die Kategorie-Sperre auf und
löst über den normalen Evidenz-Pfad die Abweisung aus. Im Log steht dann
`reject_path: "operator-rule"`.

**Warum die Kategorie-Sperre fallen muss:** Genau daran scheiterte der
bisherige Weg. Die Zimmeranfragen vom 04.09. wurden als `personal` eingestuft
- geschützte Kategorie, nie abweisbar. Eine Regel, die diesen Schutz nicht
aufheben darf, löst das Problem nicht. Dass hier eine Konfigurationszeile über
die Kategorie bestimmt, ist die bewusste Eskalation dieses Features; sie
greift ausschließlich dort, wo jemand selbst eine Regel geschrieben hat.

**Warum das vertretbar ist**, obwohl ein Modellurteil im Spiel ist: Die Frage
ist eng - *„zielt diese Mail darauf ab, bei uns zu übernachten?"* ist
Leseverständnis, nicht die schwankende Gesamteinschätzung „ist das Spam". Ohne
hinterlegte Regel wird ein gemeldetes `true` außerdem verworfen, ein
halluzinierter Treffer kann also nichts auslösen.

**Fest verdrahtete Ausnahme - es zählt die Richtung, nicht das Thema:** Eine
Regel trifft immer nur, was von außen an den Empfänger herangetragen wird.
Post zu einem eigenen Vorgang - bestellte Ware, gebuchte Reise, angeforderte
Unterlagen, beauftragte Leistung - erfüllt **nie** eine Regel, auch wenn sie
thematisch genau darauf passt und die Regel das nicht ausdrücklich ausnimmt.

Das gilt für jede Regel, nicht nur für Buchungen: „keine
Paketbenachrichtigungen" darf nicht das selbst bestellte Paket treffen, „keine
Rechnungen von Unbekannten" nicht die angeforderte Rechnung. Ohne diese
Klammer würde jede thematisch formulierte Regel beide Richtungen desselben
Themas erwischen - und damit ausgerechnet Transaktionsmail, hinter der niemand
sitzt, der einen Bounce bemerkt.

**Regeln als Grundsatz schreiben, nicht als Liste.** Das ist der teuerste
Fehler bei diesem Feature, und er sieht wie Sorgfalt aus. Zwischen dem 14. und
16.09. wuchs eine Hotel-Regel von einem Satz auf zwei Aufzählungen - und jede
neue Mail brachte eine Rolle, die auf keiner Liste stand: erst Gäste, dann
Agenturen, dann ein Bewerber. Ein Modell liest eine Aufzählung als
**Definition**, nicht als Beispiele; alles daneben fällt durch. Der Prompt
weist es seit 17.09. ausdrücklich an, zuerst den allgemeinen Satz zu prüfen
und Beispiele als Beispiele zu behandeln - verlassen sollte man sich darauf
nicht. Ein Satz zur Rolle plus ein Satz zur Ausnahme trägt weiter als jede
Liste:

> Wir sind kein Hotel und kein gastgewerblicher Betrieb. Weise jede Mail ab,
> deren Absender voraussetzt, dass wir ein solcher Betrieb sind - unabhängig
> davon, was er will. Ausnahme: Hotels, die unsere Kunden für Foto- und
> Videoproduktionen sind; die behandeln uns als Dienstleister.

**Echtheit schützt nicht vor einer Regel** (seit 17.09. im Prompt). Eine
Regel fragt nicht, ob eine Mail echt, höflich oder von Hand geschrieben ist,
sondern nur, ob das Muster zutrifft. Am 16.09. kam eine ernst gemeinte
Bewerbung eines realen Menschen mit echtem Lebenslauf - `personal`, Confidence
0.95, Ham-Bonus −2.57. Unerwünscht war sie aus genau einem Grund: Der Absender
bewarb sich auf eine Stelle im Gastgewerbe bei einer Firma, die keines
betreibt.

**Eine Mail aus nichts als einem Link erfüllt nie eine Regel** (seit
02.10.). Am 01.10. teilte der Geschäftsführer vom privaten iPhone einen
booking.com-Link an ein Firmenpostfach - kein Betreff, kein eigener Text.
Das Modell schloss daraus „Absender hält uns für ein Hotel“, und die
Hotel-Regel wies die Mail ab, bei einer Firma, die laut Kontext für Hotels und
Buchungsportale produziert. Ein Link zeigt, was der Absender *ansieht*, nicht
wofür er den Empfänger *hält*. Der Prompt sagt das jetzt ausdrücklich, und im
Code kann `operator-reject-rule` nicht mehr entstehen, wenn ohne die Links
höchstens 200 Zeichen Text übrig bleiben (`linkOnlyMail()`). Die echten
Hotel-Maschen haben immer Text: Anrede als Unterkunft, Beschwerde, Buchung.

**Eine Listenmail wird von einer Regel nur einsortiert, nie abgewiesen**
(seit 05.12.). Hat die Mail einen `List-Unsubscribe`- oder `List-Id`-Kopf und
meldet das Modell einen Regel-Treffer, entsteht kein `operator-reject-rule`.
Die Mail landet trotzdem im Junk – die Regel sagt ja „unerwünscht“ –, auch in
sonst geschützten Kategorien (nicht bei der Antwort auf eigene Post und nicht,
wenn der Empfänger den Absender selbst aus dem Junk geholt hat). Der
`ai-confident`-Pfad bleibt in diesem Fall ebenfalls zu: Die Spam-Sicherheit
des Modells ist von derselben Lesart gefärbt. Andere starke Belege
(Blockliste, Markenfälschung …) weisen wie bisher ab.

Anlass: Vom 04. auf den 05.12. lief GLM 5.3 Flash als Zweitmeinung neben
gpt-oss-120b. Beide haben die Hotel-Regel je einmal verdreht, beide an einem
Newsletter, der den Empfänger als **Gast** anspricht – gpt-oss den
Adventskalender einer Restaurantkette, GLM den Winter-Newsletter eines
Hotels. Das ist genau der Fall, den die Richtungs-Ausnahme ausnimmt. Werbung
*für* ein Thema und eine Anfrage *an* den Empfänger zu diesem Thema liegen für
jedes Modell nah beieinander. Die Fälle, für die die Regeln geschrieben
werden, sind Einzelanfragen ohne Listenkopf; Massenversand an den Empfänger
als Anbieter ist unwahrscheinlich. Im Log: `rule_on_list: true`, in `reason`
der Zusatz `[operator rule on list mail: junk, not reject]`.

**Kontrolle:** Report-Gruppe „Eigene Reject-Regel hat gegriffen" listet jeden
Treffer. Solange eine Regel neu ist, gehört da hineingeschaut.

**Warum keine Regel je gegriffen hat (bis 17.09.).** Das Antwortschema in
`responseSchema()` geht mit `strict: true` und `additionalProperties: false`
an den Anbieter - das Modell darf also **nur** Felder liefern, die dort
stehen. `reject_rule_match` stand nicht darin. Der Prompt verlangte ein Feld,
das der Anbieter dem Modell zugleich verbot.

Das erklärt den ganzen Verlauf: Am 14.09. erkannte das Modell eine
Zimmerbuchungs-Masche korrekt und schrieb `reject_rule_match true` in den
Begründungstext - nicht aus Schlamperei, sondern weil das der einzige Weg
war, der ihm blieb. Die damalige Diagnose („das Modell hält sich nicht an das
Schema") war falsch, und der daraufhin gebaute Freitext-Fallback kurierte ein
Symptom. `reject_path: "operator-rule"` war bis dahin in keinem Log zu
finden, weil er nicht erreichbar war.

Seit 17.09. stehen `reject_rule_match` und `reject_rule_confidence` in
`properties` **und** in `required` (bei `strict` ist beides Pflicht). Die
Fixture-Gruppe `_antwort_schema` prüft das echte Schema, nicht eine
Nachbildung - genau daran ist der Fehler wochenlang vorbeigelaufen, weil die
Tests nur `ruleMatchSignal()` mit von Hand gebauten Arrays fütterten.

**Eigene Confidence für die Regelfrage.** Bis 17.09. entschied die globale
`confidence` über den Regel-Treffer. „Zu 95 % sicher, dass das persönliche
Post ist" galt damit als „zu 95 % sicher, dass die Regel greift" - zwei
unabhängige Urteile an einer Zahl. `reject_rule_confidence` ist jetzt ein
eigenes Feld; fehlt es (Anbieter ohne Structured Outputs), gilt wie bisher
die globale.

**Die Regel schlägt Profil- und Markenvertrauen.** Der Prompt sagt dem Modell,
Echtheit schütze nicht vor einer Regel - der Code hielt sich nicht daran: ein
Trusted-Sender-Profil oder eine per DMARC beglaubigte Marke verhinderten die
Ablehnung, und ein Profil-Treffer ließ die Mail sogar vor dem KI-Aufruf
durch, sodass die Regel nie gestellt wurde. Beides sagt aber nur „der Absender
ist echt", und genau das bestreitet eine Regel gar nicht. Seit 17.09. gilt
für den Regelpfad nur noch eine Sperre: die Antwort auf **unsere eigene**
Post. Und liegt für einen Empfänger eine Regel vor, gibt es für ihn keinen
Auto-Pass mehr - der gesparte API-Call ist eine nie gestellte Regelfrage
wert.

**Wo die Antwort gelesen wird.** Das Feld ist der reguläre Weg; der
Freitext-Fallback bleibt als Netz für Anbieter ohne Structured Outputs.
In derselben Antwort waren auch `red_flags` und `claimed_brand` leer; bei
niedrigem `reasoning_effort` füllt das Modell zuverlässig `category`,
`confidence` und `reasoning`, alles andere nach Tagesform.

`ruleMatchSignal()` akzeptiert deshalb beides. Ein **gesetztes** Feld gilt
immer, auch wenn es `false` sagt - ein ausdrückliches Nein darf nicht vom
Fließtext überstimmt werden. Nur wenn das Feld ganz fehlt, wird im
Begründungstext nachgesehen, und dort zählt ausschließlich die ausdrückliche
Bejahung direkt hinter dem Feldnamen.

Das Log hält fest, welcher Weg gegriffen hat - `reject_rule` ist `""` (kein
Treffer), `"field"` oder `"text"`. Häufen sich `"text"`-Einträge, antwortet das
Modell schlampig; das ist ein Grund, den `reasoning_effort` anzuheben, aber
kein Grund für einen Fehlalarm.

### Warum das keine Struktur-Evidenz ist

Der Rollenbruch ist ein **Urteil des Modells**, kein maschinell prüfbarer
Fakt - und `strongEvidence()` ist per Definition die Menge der Belege, die
*nicht* vom Modell stammen. Ihn dort einzutragen würde die Kernzusicherung
des Systems aushebeln (ein Reject braucht eine zweite, unabhängige Quelle).
Er wirkt deshalb ausschließlich über Kategorie und Confidence des Modells und
läuft danach durch alle bestehenden Deckel: Eine Mail kann dadurch im Junk
landen, aber nicht allein deswegen abgewiesen werden.

### Kosten und Datenschutz

Ein KI-Aufruf pro Domain, einmalig plus wöchentliche Auffrischung für neue
Domains - Centbeträge. Pro Mail kommen ~30-60 Token Prompt dazu, kein
zusätzlicher Aufruf. Übertragen wird die eigene, öffentliche Website an den
bereits beauftragten KI-Anbieter; dauerhaft gespeichert wird nur der eine
Beschreibungssatz, nicht der Rohtext der Seite (Impressumsseiten enthalten
personenbezogene Daten).

## Sender-domain reputation (domain_ranks.sqlite)

Real German retailers - Tchibo, Zooplus, Baldur-Garten - kept swinging
between "newsletter" (score 0) and "spam" (score up to 10) for structurally
identical mail: same domain, same `list_headers: true`, same red flags,
different day. `evidence` was empty in every one of those cases - nothing
structural backed the "spam" verdicts, it was pure model inconsistency on
subjective tone (an aggressive "FLASHSALE" subject line scored spam, a mild
one the same day scored 0).

The existing brand list (`getImpersonationBrands()`/`knownBrandDomains()`)
couldn't fix this: it's a yes/no membership check, and these domains simply
aren't on it - not because the list is broken, but because Majestic Million
ranks *worldwide* linkage, and a national retailer's backlinks stay mostly
national. Checked against the real Majestic Million data: `tchibo.de` ranks
23,080th globally, `zooplus.de` 41,798th, `baldur-garten.de` 282,431st - all
well outside any cutoff that stays small enough to avoid noise (see below).

### Why a number, not another list

`ai-filter-rank.sh` stores the *rank itself* for the full Majestic Million
(~1 million domains) rather than extracting a filtered "brand" subset with a
cutoff. This sidesteps the cutoff problem entirely - there is no threshold to
pick, the model sees the actual number and weighs it. Checked directly
against the real dataset before building this: raising a brand-extraction
cutoff far enough to catch `baldur-garten.de` (rank 282,431) pulls in ~33x
more entries than the default brand-list cutoff, including a meaningful
fraction of gambling/pharma-adjacent domains and, more relevantly, generic
single-word "brands" (`global` -> `global.toyota`, `best` -> `best.com`) that
would cause false `brand-claim-vs-known-domain` hits on any innocent sender
whose company name happens to contain a common word. A raw rank lookup by
the sender's own domain avoids that: there is no brand-label extraction, so
no generic-word collision is possible.

### Why SQLite, not a PHP array

The checker runs 4 request workers in parallel
(`PHP_CLI_SERVER_WORKERS=4`), each its own OS process with its own memory -
a PHP static-cached array is not shared between them. Measured directly: a
1-million-row associative array costs **~120 MB per worker**, ~480 MB total,
against a documented baseline of ~50 MB for the whole container. SQLite
instead reads only the handful of disk pages a single query touches, and the
OS page cache is shared across all 4 workers automatically since they all
read the same file. Measured: near-zero additional PHP memory per lookup,
0.2-1.2 ms per query. `pdo_sqlite` is added in the Dockerfile for this
(the official `php:8-cli` image does not ship it, same situation as
`pdo_mysql`).

```bash
ai-filter-rank.sh              # download (~80 MB) + rebuild
ai-filter-rank.sh --status     # row count, size, age
ai-filter-rank.sh --show tchibo.de
```

`install.sh` builds it once and schedules a weekly refresh
(`/etc/cron.d/ai-filter-rank`, Sundays 06:00); an existing database with
fewer than 500,000 rows is treated as damaged and rebuilt, same guard as the
brand list.

### What goes into the prompt, and how it's meant to be weighed

`senderRankLine($mail['from_domain'])` looks up the sender domain and produces
one line: `Absender-Domain-Rang: global 23080, .de-Rang 572`, or
`nicht gelistet` if neither the domain nor its registrable parent is in the
top ~1 million, or the database doesn't exist yet (fails silently to "no
data", never an error). The system
prompt tells the model to weigh a good rank *strongly* - a domain established
enough to rank at all took years of real, broad linkage to get there, which
is not something a fresh phishing domain can fake - and explicitly that
promotional tone (discounts, emoji, urgency) is normal for an established
retailer and not itself a spam signal once the rank backs the sender up.
"Not listed" is explicitly framed as *no signal either way* - small, new, or
purely local senders (clubs, small businesses, new startups) are extremely
common and legitimate.

### Subdomain senders

Majestic lists registrable domains, not subdomains - `sage.com` is ranked
3,225rd, `credit.sage.com` is not in the list at all. A plain exact-match
lookup therefore reported `nicht gelistet` for exactly the senders that use a
dedicated subdomain for transactional and bulk mail, which is most large
companies. Observed on 09./10.09.: `credit.sage.com`, `mail.hiscox.de` and
`email.mydealz.de` all lost the signal this way, and all three were judged
more harshly than they should have been (the Sage one as `phishing`).

When the exact host misses, `registrableDomain()` derives the parent and it
is looked up as well - but the result is **not** presented as the sender's own
rank. Both facts go into the prompt side by side:

```
Absender-Domain-Rang: credit.sage.com nicht gelistet; uebergeordnete Domain sage.com: global 3225, .com-Rang 1670
```

This is deliberate. A silent fallback would hand every subdomain its parent's
reputation invisibly, which is right for `credit.sage.com` and wrong for any
platform that hands out subdomains to anyone (site builders, blog and hosting
services) - and telling those apart by code would need a complete, permanently
maintained platform list. The prompt instead explains the two-part format and
asks the model to judge whether the subdomain plausibly belongs to the
company, which is the same "give it the number, let it weigh it" approach the
rank feature is built on.

`registrableDomain()` guards against public suffixes: `organisationalLabels()`
would reduce `mail.n26.co.uk` to `co.uk`, which is itself in the list (rank
112,412), so every `.co.uk` sender would inherit a country suffix's rank. A
registry label (`co`, `com`, `org`, `net`, `ac`, `gov`, `edu`, `mil`) in front
of a two-letter ccTLD is treated as a suffix and one more label is taken.
Where that heuristic misses, the lookup simply finds nothing - the failure
mode is the old "not listed", never unearned trust.

For category, confidence and scoring this remains prompt context only: rank
is not a `strongEvidence()` class, gives no negative points and creates no
score cap. Its one code-level use is the narrow lone-`foreign-domain` reject
guard described above, using only an exact From-domain rank. A good rank
doesn't exempt a domain from anything else the filter checks: an established
domain stays established even when its mailbox is hijacked, so
`hijacked-reply-to`, a business-context role conflict, or any other structural
evidence still applies exactly as before.

## Attachments with active content

Of an attachment the checker used to see name, type and size, and judged the
extension. The common malicious attachments are no longer programs but text
files that act when opened: an HTML page with a rebuilt login form, an SVG
"image" carrying a script, a calendar invite with a link or call-back number.
Macro documents are already rejected by mailcow itself (olefy: auto-exec plus
suspicious keyword is +20, so the checker is never asked).

**What the Lua module sends** (all three added on 14.11.):

- the content of HTML, SVG and calendar parts - head and tail, at most three,
  Base64-encoded so that any charset survives the JSON request
- the file names **inside** archives, which Rspamd reads anyway
- Rspamd's own findings that were computed and discarded: encrypted and
  nested archives, extension mismatch, the olefy macro verdict, hidden text

**What the checker does with it** (`attachmentFindings()`):

| Finding | Meaning | Evidence |
|---|---|---|
| `credential-form` | password field in an HTML/SVG attachment | `attachment-credential-form` |
| `obfuscated-script` | script that decodes its own content (`atob`, `unescape`, `eval`, long encoded blob) | `attachment-obfuscated-script` |
| `script`, `redirect` | code is executed / the page forwards elsewhere | hint only |
| `link`, `phone-number`, `embedded-file` | calendar invite carrying one of these | hint only |
| executable inside an archive | `archive-contains:js` | `archive-dangerous-content` |

The model gets a **skeleton**, not the document: title, 300 characters of
visible text, forms and inputs, scripts with encoded blobs collapsed, link
targets. An attachment can also be a real invoice, and its content is none of
the AI provider's business. For calendar invites the attendee list is left
out. `ATTACHMENT_CODE_CHARS` (3000) caps the excerpt.

The analysis works one way only. An active attachment removes any ham credit
and the "reputable advertiser" protection, but nothing in an attachment can
make a mail look better. The three evidence classes start on probation: they
show in the report and cannot carry a reject. A password field also occurs in
portals for encrypted mail, and an archive with an executable is what a
software supplier sends.

Not covered: QR codes in images and PDFs, and macro source code. Both need a
separate extraction container.

## Campaigns: the same text from many senders

On 12.11. the same knife advertisement arrived from four throwaway domains
within a day. Each domain was new and unburdened - which is why such senders
rotate them. The text is what they cannot rotate.

`campaignFingerprint()` reduces the cleaned mail text (links, addresses and
numbers removed) to the ten smallest hashes of all three-word sequences. Two
texts count as the same when they share `CAMPAIGN_MIN_SHARED` (6) of them, so
a different greeting or an inserted name does not matter. For
`CAMPAIGN_WINDOW_HOURS` (48) the checker remembers which senders the text
came from and how many mailboxes it reached:

| Flag | Condition | Effect |
|---|---|---|
| `same-content-from-several-senders` | `CAMPAIGN_MIN_SENDERS` (3) different senders; not a matched profile, verified brand, established domain or reply to our mail | shown to the model; evidence `campaign-sender-rotation`, on probation |
| `measured-bulk` | `CAMPAIGN_MIN_MAILBOXES` (3) mailboxes | shown to the model as a fact about mass mailing, **not** as a spam signal; overrides the model's `mass_mailing` |

Honest cases exist for the first one - an association's circular that every
branch forwards from its own domain, or the standard confirmation text of a
shop system - hence probation. Stored are fingerprint, sender key and a hash
of the mailbox, for seven days. Mails under `CAMPAIGN_MIN_WORDS` (40) words
get no fingerprint. The flags are yes/no rather than counts, otherwise every
additional recipient would change the prompt and defeat the verdict cache for
exactly the mass mailings it is meant for.

## Platforms that relay third-party text

A PayPal invoice, a DocuSign request, a Google Calendar invite: the mail
really comes from there, SPF/DKIM/DMARC pass, every link points to the real
platform - only the **text** was entered by a stranger ("your account was
charged 499 EUR, call now"). According to KnowBe4, about one in five phishing
mails went through such a platform in 2026.

Until 14.11. this was a blind spot. A trusted-sender profile match (PayPal is
built in) passed the mail **without a model call**, and `verified-brand` was
described to the model as a very strong ham signal. Both answer "is the
sender real?", which is the wrong question here.

For the platforms in `relayPlatformFor()` (PayPal, DocuSign, Adobe Sign,
Dropbox, SharePoint, Google's calendar/forms/sharing senders, Intuit, Xero,
Square, WeTransfer, Canva, Calendly, Typeform, Jotform) and strong
authentication:

- no auto-pass; the model always sees the mail
- flag `platform-relayed-content:NAME`, and `platform-content-phone-number`
  when the text carries a phone number
- a confident `phishing`/`fraud` verdict may lift the mail to the junk
  threshold although the sender is verified
- **never** a reject because of it: the platform is real, and a mistake
  would hit real invoices

An ordinary receipt stays `transactional` and keeps its ham credit. Google's
own mail (account alerts, Play) is not treated as relayed.

## Lookalikes of your own domains

`rnoving-pictures.de`, `moving-pictures.co`, `movingpictures.de`: whoever
writes from such a domain wants to be taken for a colleague - the shape CEO
fraud arrives in. The brand check does not see it, because your own company
is in no brand list.

`ownDomainLookalike()` compares the registrable sender domain with each of
your domains: one character apart (two for names of ten or more), equal after
resolving confusable characters (`rn`/`m`, `vv`/`w`, `0`/`o`, `1`/`l`,
dropped hyphen), or the same name under another ending - the last only from
eight characters, otherwise every company that happens to be called "karrer"
would match. Never for a domain with its own Majestic rank (an established
other company), never for names under five characters.

Effect: flag `own-domain-lookalike:DOMAIN` for the model, no ham credit, no
auto-pass, evidence `own-domain-lookalike` on probation.

## Weekly balance (ai-filter-report.sh --quality)

There was no number for whether a change made the filter better or worse -
only individual cases. Recipients' corrections are such a number, and they
need no stored mail text:

```
Woche          einsortiert  zurueckgeholt       zugestellt  aussortiert
08.11.-14.11.     212      3    1.4 %       540      7    1.3 %
```

- **False alarms:** senders rescued from Junk or released from quarantine,
  against everything the filter sorted into junk or rejection.
- **Misses:** senders moved to Junk by hand, against everything delivered to
  the inbox.

Both are lower bounds - not everyone rescues a newsletter, and many delete
spam instead of moving it. The trend from week to week is what counts. The
checker keeps two daily counters (`volume`), the nightly import counts only
**new or changed** decisions (`corrections`); neither holds an address. The
balance is part of Monday's report and printed on demand with `--quality`.

## Notice about newer versions (ai-filter-version.sh)

Nothing is installed automatically, on purpose. An automatic update would
mean that whoever can write to the repository's main branch runs code as root
on every mail server at night, on all of them at once; a pre-check catches
broken code, not hostile code.

`ai-filter-version.sh` only asks: a `git fetch` (the working tree of the
repository directory stays untouched), a comparison with what is
**installed** here, and on Mondays at 07:30 a mail to the report address for
as long as the server is behind - with the list of changes and the exact
command to apply them. `install.sh` records the installed commit in
`data/ai-checker/update.conf`, so a `git pull` without a following
`install.sh --upgrade` counts as behind too.

```bash
ai-filter-version.sh             # show the state and look for news
ai-filter-version.sh --disable   # stop the weekly mail
```

Recipient and sender are those of the report (`ai-filter-report.sh --set-to`
/ `--from`). Without a recipient, or when the repository cannot be reached,
the cron run ends silently.

## Offer type and mass mailing (OFFER_TYPE_RULES)

"Newsletter or cold outreach" used to hang on the category alone, and for
the same kind of mail the model picks it one way today and the other way
tomorrow. Since 12.11. it also answers two questions it can read off the
mail, independent of the category:

- `mass_mailing` - identical text to many recipients, or individually written?
- `offer_type` - `product_or_content` (the sender's own products, content or
  events, addressed to customers), `service_for_recipient` (a service for the
  recipient's business: web design, SEO, leads, staffing, ...) or `none`.

The Lua module additionally reports RFC 8058 one-click unsubscribe
(`List-Unsubscribe-Post` plus an https target), shown to the model as
`one-click-unsubscribe`. Gmail and Yahoo require it from bulk senders;
outreach tools sending from ordinary mailboxes usually lack it.

Two rules follow, both logged as `offer_rule` in `stats.log`:

| Rule | Condition | Result |
|---|---|---|
| `list-newsletter` / `established-advertiser` | category `spam`; `mass_mailing`; `product_or_content`; strong auth; **no** structural evidence; recipient has not junked the sender; and the sender is reputable - either a list with one-click unsubscribe, or a domain (its registrable domain counts) within the global top 100,000 | Scored like `marketing` (at most 5 points instead of 10), no junk floor, no ai-confident reject. A mail Rspamd already dislikes still lands in junk |
| `cold-outreach` | category `marketing` or `newsletter`; `service_for_recipient`; sender never reached this recipient's inbox and was not rescued; not an established domain; history running for at least `HISTORY_MIN_DAYS` | Junk floor, even with an unsubscribe link. Never rejectable through this |

`cold-outreach` stays silent for the first three weeks after the update:
until the history has run that long, every sender would look new.

The operator's yardstick behind the first rule: a reputable company only
sends advertising to people who asked for it. Until 13.11. the rule merely
removed the junk floor, and the model's own score for `spam` (up to 10)
carried the mail over the threshold anyway - on 12.11. an Imagen product
mailing with one-click unsubscribe landed in junk at 6.84 + 1.56 = 8.40 with
the rule applied, and a Trip.com newsletter at 8.32. Of the ten mails that
day classed `spam` + `product_or_content`, the other eight (throwaway
domains, a hijacked government account, an affiliate list) all carried
structural evidence or only medium authentication, which is exactly what the
rule excludes.

The price: an unwanted but cleanly sent advertising list from an established
domain, or one with one-click unsubscribe and no evidence against it, now
reaches the inbox. A recipient who moves it to Junk settles that for their
mailbox (`recipient-junked-sender`). Setting
`OFFER_TYPE_RULES` to `false` switches both rules off and keeps the logging.

## Per-mailbox thresholds

mailcow lets every mailbox set its own junk and reject threshold. Until
12.11. the checker calculated with 8 and 15 regardless: for a mailbox that
rejects at 10, a "protected" category capped at 12 could be rejected, and for
one that junks at 5 the junk floor overshot.

The Lua module now sends the thresholds that apply to the mail
(`task:get_metric_threshold`), and the checker converts the scale rather than
each limit: Rspamd's score is mapped onto the standard scale (junk 8, reject
15), all logic runs unchanged, and the contribution is mapped back. Below the
junk threshold the score is only shifted - a point stays a point, Rspamd's
symbol weights do not change with a mailbox's threshold - and between junk
and reject it is stretched. This guarantees exactly: standard total >= 8 if
and only if real total >= the mailbox's junk threshold, and the same for
reject.

With standard thresholds, an older Lua module or implausible values (below 1,
above 30/100) the conversion is the identity and nothing changes. A mailbox
set to "deliver everything" (thresholds of 9997 and above) is skipped by the
Lua module altogether - nothing can land in junk there, so the call would be
paid for and without effect. `skip_score_above` follows the mailbox's own
reject threshold.

In `stats.log`, a mail for such a mailbox carries `thresholds`;
`rspamd_score`, `ai_score` and `total_score` are then in the mailbox's scale,
`model_score` and `ai_score_raw` in the standard scale.

## Recipient relationship (ai-filter-feedback.sh, relationship.sqlite)

Whether a mail was subscribed to is not written in the mail. The model has to
guess, and both remaining error classes hang on that guess: the subscribed
newsletter the model calls `spam` (the junk floor then lifts it to 8), and
the cold outreach with an unsubscribe link it calls `marketing` (no floor,
inbox). The only place the answer actually exists is the mailbox.

Two local sources, neither of which leaves the server:

| Source | Written by | Meaning |
|---|---|---|
| `feedback` | `ai-filter-feedback.sh`, nightly | Mail carrying the spam header that sits in the **inbox** and was **moved** there (its saved date is later than its received date) was moved out of Junk by the recipient -> `rescued`. Mail **without** the spam header in **Junk** was moved there by hand -> `junked`. Newest decision per mailbox and sender wins, valid for `FEEDBACK_MAX_AGE_DAYS` (180) |
| `history` | the checker, per mail | How often and since when a strongly authenticated sender reached this recipient's **inbox**. Mail we sorted into junk ourselves does not count, otherwise persistent advertising would unlock itself over time |

The sender key is the registrable From domain; for freemail it is the full
address.

### Whose decision counts (FEEDBACK_SCOPE)

Since 15.11. a decision applies to the **whole server**, not only to the
mailbox that made it. When one user rescues a sender's mail from Junk or
moves it there, that holds for every mailbox:

- **The newest decision wins**, whoever made it. A mistake corrects itself in
  both directions: what one user junks wrongly, the next one rescues. Giving
  rescues permanent priority instead would have made any spam untouchable
  that somebody once rescued.
- **A user's own decision beats everyone else's**, even an older one.
  Otherwise two users with different tastes would switch each other's
  newsletter on and off.

This is deliberately different from the large providers, which let every
mailbox learn for itself: on a server of this size, a colleague's decision is
the best information there is about a sender. The price: if **one** user's
mail client moves mail to Junk on its own, that applies to everyone until the
next opposite decision - put such mailboxes into `feedback_exclude.txt`.

The effects below are unchanged: they touch advertising only, never lead to a
reject, and protection needs a verified sender without structural evidence.
In `stats.log`, `relationship.by` says whose decision it was (`own` or
`server`); the model sees `recipient-...` or `server-...` flags accordingly.
`AI_FILTER_FEEDBACK_SCOPE=mailbox` in the `ai-checker` service's environment
restores the per-mailbox behaviour.

What follows from it (`relationshipEffect()`):

| Effect | Condition | Result |
|---|---|---|
| `force-floor` | recipient junked this sender; category `spam`/`clickbait`/`pharma`/`marketing`/`newsletter`; not a proven reply | Total is lifted to the junk threshold, even with an unsubscribe link. Never rejectable through this. Transactional and personal mail from the same sender is untouched |
| `protect` | recipient rescued this sender; auth strong; no strong structural evidence; category not `phishing`/`fraud` | No junk floor, no ai-confident reject, and the AI's own positive share ends just below the junk threshold. Rspamd's own score is not rescued |
| `lift-floor` | at least `HISTORY_MIN_INBOX` (3) inbox mails over at least `HISTORY_MIN_DAYS` (21); list mail with strong auth and no evidence; category `spam`/`clickbait` | No hard jump to the junk threshold on the model's word alone; its own graduated score still counts |

Protection is only ever given to a verified sender and never against
structural evidence - the account behind a subscribed newsletter gets
hijacked too.

### Modes

`RELATIONSHIP_MODE` is `on` by default since 12.11.: the effects above apply
and the model sees three flags (`recipient-rescued-sender`,
`sender-history:N-inbox-mails-over-D-days`, `recipient-junked-sender`).

`shadow` records both sources and shows under `relationship` in every
`stats.log` line what *would* have happened (`"applied": false`) without
touching prompt or score; `off` reads and writes nothing. To change the mode,
add one line to the `ai-checker` service in `docker-compose.override.yml` and
recreate the container (`docker compose up -d ai-checker`):

```yaml
    environment:
      - AI_FILTER_RELATIONSHIP_MODE=shadow
```

### Several recipients

Rspamd scores a delivery, not a recipient, so a mail to several mailboxes
gets one score. Until 12.11. only the first recipient counted. Now the
gentler reading applies: for each recipient the decision that counts is
determined as above (own first, otherwise the server's newest), and the
delivery is protected as soon as that is "rescued" for **one** of them or
one has the sender arriving for weeks. It is forced into junk only when it
is "junked" for **all** of them. History is counted for every recipient.

### Releases from quarantine

A release from mailcow's quarantine is the clearest verdict a recipient can
give: the filter pushed the mail into junk or rejection, and they explicitly
disagreed. It left no trace the feedback script could use, though. mailcow
re-injects a released mail through its own Postfix port (590) on which all
filters are switched off - Rspamd and the checker never see it again - and
renames its `X-Spam-Flag` first, so it sits in the inbox looking like
ordinary mail. Afterwards mailcow deletes the quarantine row.

Since 13.11. the checker remembers what it lifted over the junk threshold:
mailbox, a hash of the Message-ID, sender (`recordFlagged()`, table
`flagged`, kept 45 days). When the nightly scan finds exactly that mail in
the inbox **without** the spam header, it was released, and the sender counts
as `rescued` for that mailbox - same effect as moving mail out of Junk. The
daily report lists new releases under "Vom Empfaenger aus der Quarantaene
freigegeben".

Limits and safeguards:

- Only mailcow's default release format `raw` keeps the original headers.
  With `attachment` the delivered mail is a new one and nothing is detected.
- Mail Rspamd rejects on its own score never reaches the checker and is not
  remembered; a release of such mail goes unnoticed.
- If the same Message-ID later arrives regularly below the threshold, the
  record is deleted. Otherwise a sender could follow up their spam with a
  harmless mail carrying the same ID and register as released.
- The sender of the inbox mail must match the remembered one.
- mailcow's `X-Pre-Release-Spam-Flag` header is deliberately **not** used:
  any sender can write it into their own mail.
- A delivery forced by a whitelist entry is not remembered.

### Mailboxes that only mark spam

A mailbox set to "only mark spam" in mailcow leaves flagged mail in the
inbox. There, every spam mail would count as rescued, so the import skips
rescues for a mailbox with at least 5 flagged mails in the inbox and more
than in Junk ("Uebersprungen" in the output).

Since 25.11. only mail that arrived **directly** in the inbox counts for that
rule. Dovecot keeps a mail's received date when it is moved and sets a new
saved date; when the two are at least 5 seconds apart, the mail was moved,
and that is a rescue, not a sign of "only mark". Until then, a recipient who
emptied Junk and rescued five mails was taken for a mark-only mailbox and
lost every rescue - a sender rescued five times kept landing in Junk. A
flagged mail delivered straight to the inbox is no longer read as a rescue
at all.

### What the script reads

Per mailbox, only Inbox and Junk, only mail saved in the last 14 days
(`--days N`), and only these header fields: `From`, `X-Spam-Flag`/`X-Spam`,
`Message-ID` (compared as a hash), the saved and the received date. No subject, no body, no attachments. It stores mailbox
address, sender key, `rescued`/`junked` and a date in
`data/logs/ai-checker/relationship.sqlite` (root, `0600`). This is a new kind
of processing - recipients' sorting behaviour - and belongs in your records
of processing.

```bash
ai-filter-feedback.sh --dry-run          # show findings, store nothing
ai-filter-feedback.sh --status
ai-filter-feedback.sh --show anna@example.com
ai-filter-feedback.sh --forget anna@example.com [sender]
```

To leave mailboxes or whole domains out, list them in
`data/ai-checker/feedback_exclude.txt` (template next to it). Do that for
shared, archive and abuse mailboxes where nobody sorts.

A mailbox that keeps tagged mail in the inbox (mailcow's "tag only" setting)
never *rescued* anything. The import recognises this - more tagged mail in
the inbox than in Junk, and at least five - and ignores that mailbox's
rescues, naming it in the output. A mail client with its own junk filter
(Thunderbird) produces `junked` entries the user did not make by hand; if
that misfires, exclude the mailbox.

## Provider profile (provider.conf)

The three `_DEFAULT` constants below are the shipped values. If
`data/ai-checker/provider.conf` exists, its keys win:

```ini
endpoint = https://openai.inference.de-txl.ionos.com/v1/chat/completions
model = openai/gpt-oss-120b
token = eyJ...
cost_per_call = 0.00034
reasoning_effort = low
api_timeout = 25
```

`reasoning_effort` and `api_timeout` exist because answer time is a property of
the model, not of the code. Measured against IONOS:

| Model | reasoning_effort | Answer time |
|---|---|---|
| `openai/gpt-oss-120b` | medium | 1.6 s |
| `openai/gpt-oss-120b` | low | 0.5 s |
| `Qwen/Qwen3.5-397B-A17B` | medium | 26.5 s |
| `Qwen/Qwen3.5-397B-A17B` | low | 14.6 s |

This matters more than it looks. The checker sits synchronously in the delivery
path with four PHP workers, so sustained throughput is roughly
`workers / answer time`. At 26 s that is nine mails a minute - fine on average,
but a burst of twenty arriving together puts the last one past rspamd's
`http_timeout`, and the filter fails open exactly when a spam wave hits.

Leave `reasoning_effort` empty to let the provider decide (IONOS defaults to
`medium`).

### The timeout chain

Three clocks run at once, and their order decides *how* the filter breaks:

```
api_timeout  <  http_timeout  <  task_timeout
   (profile)     (lua settings)    (rspamd)
```

If `http_timeout` expires first, the Lua module fails open and the mail is
delivered without an AI verdict - unfortunate but harmless. If `task_timeout`
expires first, rspamd forces a **soft reject** and the mail is deferred with a
`4.7.1`. The order must therefore never invert.

`ai-filter-model.sh --timeout N` sets all three together, keeping fixed margins,
and restarts both containers. `ai-filter-healthcheck.sh` fails if the order is
ever broken by hand.

`api_timeout` is a **total** budget, not a per-attempt one. The binding limit
is not the module's `http_timeout` but rspamd's global `task_timeout`, 25 s on
mailcow. When that expires rspamd forces a **soft reject** - the mail is
deferred with a `4.7.1`, not merely delivered unscored. A retry after a full
timeout would always blow past it, so the checker only asks a second time if
there is time left in the budget. Keep `api_timeout` at 20 s or below unless
you raise `task_timeout` in mailcow as well (`ai-filter-model.sh --timeout`
adjusts the whole chain).

Since 25.09. the **first attempt no longer gets the whole budget**. Before,
a stalled request used up all of it and the retry never happened - it only
ever helped after a fast failure such as an immediate 503, i.e. never in the
case that actually occurs: on 24.09. the provider stalled thirteen times
("timed out after 10002 ms with 0 bytes received"). `firstAttemptTimeout()`
now caps the first attempt at four times the median of the last 20
successful response times (at least 5 s), recorded in
`data/logs/ai-checker/api_latency.json`. With gpt-oss-120b at ~1.5 s and an
18 s budget that is 6 s for the first attempt and ~11 s for a second one. For
a slow reasoning model the cap would leave no room for a retry, so the first
attempt gets the full budget again - nothing is lost compared to before. With
fewer than five measurements it also behaves as before. `errors.log` shows
"First attempt stalled - retrying" when the split kicked in.

`cost_per_call` is what the budget guard divides `MONTHLY_BUDGET_EUR` by, so it
has to match the model you are actually paying for - switching model does not
change it on its own. `ai-filter-model.sh --cost 0.0016` sets it and prints how
many calls per month that works out to. `0` disables the limit, for a provider
that does not charge.

Do not write this file by hand - `ai-filter-model.sh` creates it, tests the
settings against the live API before writing, and sets `root`/`0600` because
the file holds your API token. `ai-filter-healthcheck.sh` fails if those
permissions are wrong. `install.sh` never touches the file, so a `--reinstall`
keeps your choice.

## Second opinion (second-opinion.conf)

A second model judges the same mail as the active one, for comparison only.
Nothing it says reaches Rspamd.

```bash
ai-filter-model.sh --second hetzner --model zai-org/GLM-5.3-Flash
ai-filter-model.sh --second ionos --model Qwen/Qwen3.5-397B-A17B   # same provider, other model
ai-filter-model.sh --second off
```

`--second` tests the model against the live API first (and lists the models on
offer if the name is wrong), then writes `data/ai-checker/second-opinion.conf`
(root, `0600` - it holds the token) and `/etc/cron.d/ai-filter-second`:

```ini
endpoint = https://inference.hetzner.com/v1/chat/completions
model = zai-org/GLM-5.3-Flash
token = ...
cost_per_call = 0.0006     ; estimate per mail, feeds the budget below
monthly_budget = 10        ; EUR; when used up, the second opinion pauses until the 1st
reasoning_effort =         ; low | medium | high, empty = provider default
timeout = 60               ; seconds - nobody waits for this answer
```

Edit the file directly to change these; it is read fresh on every run.

**How it runs.** After the checker has logged a mail the active model judged
*freshly* (`analysis_source = ai`), it writes a job to
`data/logs/ai-checker/second-opinion/` and answers Rspamd - that is all the
delivery path ever does. Cache hits, local decisions and fail-open results get
no second opinion: the first would count one spam wave a hundred times, the
others have no model verdict to compare. Every minute, cron runs
`ai-filter-compare.sh --run`, which starts `second-opinion.php` *inside* the
ai-checker container for at most 50 seconds. That process:

- builds the request with `aiRequestPayload()` - the identical system and user
  prompt the active model got, only endpoint, model and token swapped,
- sends it once (a rejected `response_format` is retried once without, as in
  operation), at most one call per 0.7 s (Hetzner allows 100 per minute),
- runs the answer through `scoreAiAnalysis()`, the whitelist decision and the
  per-mailbox scale, exactly as the router does, and works out where the mail
  would have landed (`inbox` / `junk` / `reject`),
- writes one line with both verdicts to `second-opinion.log`, and deletes the
  job.

It writes nothing to the verdict cache, the latency statistics, the
relationship database or `errors.log`. A `Reject allowed` note that the scoring
would log goes into the comparison line instead.

**Limits.** At most `SECOND_OPINION_SPOOL_MAX` (500) jobs wait; beyond that the
checker queues nothing new. Jobs older than six hours are dropped (`stale`).
Without `second-opinion.conf` the worker deletes any jobs left over.

**Reading the result:**

```bash
ai-filter-compare.sh              # summary
ai-filter-compare.sh --diff       # mail that would have landed elsewhere
ai-filter-compare.sh --category   # different category, same or different landing
ai-filter-compare.sh --errors     # timeouts, HTTP errors, parse errors
ai-filter-compare.sh --days 7     # only the last week
ai-filter-compare.sh --all        # every model pair, not just the current one
```

Only the model pair of the newest entry is counted. After a switch
(`--use`, `--second`) the log holds several pairs; the others are listed below
the summary with their counts, and `--all` shows them mixed.

The summary shows a 3x3 table (active model's landing vs. the second
opinion's), the share of identical results and categories, how often the
second model is stricter or milder, the most frequent category changes,
latency (median, 95th percentile, max) and tokens per mail for both, and an
estimated price per mail for known Hetzner models. It warns when the second
model's 95th-percentile latency is above `api_timeout` - such a model would
leave one mail in twenty unjudged in operation - and when answers hit the
token limit because the model thinks too long.

What to look at before switching: every line in `--diff` where the second
opinion says `reject` and the active model does not. One genuine mail there is
a reason not to switch, or not before the thresholds have been looked at again.

## ai-mail-checker.php constants

| Constant | Default | Description |
|---|---|---|
| `AI_API_ENDPOINT_DEFAULT` | `https://openai.inference.de-txl.ionos.com/v1/chat/completions` | OpenAI-compatible API endpoint |
| `AI_API_TOKEN_DEFAULT` | (filled in by install.sh) | Your IONOS API key |
| `AI_MODEL_DEFAULT` | `openai/gpt-oss-120b` | Model name |
| `API_TIMEOUT` | `20` | API request timeout (seconds) |
| `CONNECT_TIMEOUT` | `5` | Connection timeout (seconds) |
| `LOCAL_DOMAINS_FILE` | `local_domains.json` | Your active mailcow domains, exported hourly by `ai-filter-domains.sh`. Since 12.11. the checker reads this file instead of querying the mailcow database, and the container no longer carries the database password |
| `MAILCOW_DB_HOST` / `MAILCOW_DB_NAME` / `MAILCOW_DB_USER` | `mysql` / `$MAILCOW_DBNAME` / `$MAILCOW_DBUSER` | Legacy fallback only: used when the export file is missing **and** an older `docker-compose.override.yml` still passes `MAILCOW_DBPASS` |
| `MONTHLY_BUDGET_EUR` | `50` | Monthly budget in EUR |
| `SECOND_OPINION_SPOOL_MAX` | `500` | Jobs the second-opinion queue holds at most; beyond that the checker queues nothing new. See [Second opinion](#second-opinion-second-opinionconf) |
| `SECOND_OPINION_MAX_AGE` | `21600` | Seconds after which a queued second-opinion job is dropped instead of processed |
| `AVG_COST_PER_CALL_EUR` | `0.00034` | Estimated cost per API call, used to derive the monthly call limit. Depends on the model, so a provider profile overrides it; `0` disables the limit |
| `MAX_SPAM_POINTS` | `4.0` | Max score the AI can add for `legitimate`/`transactional`/`personal` (`newsletter`/`marketing` get `MAX_SPAM_POINTS + 1.0`; the attackable categories use `MAX_PHISHING_POINTS` instead, see below) |
| `MAX_HAM_POINTS` | `3.0` | Max score the AI can *subtract* for confident ham. Forfeited (clipped to 0) when the mail is nothing but a link from a freemail first contact, when it carries prompt injection, or - since 16.09. - when it claims a thread that does not exist here (`fake-thread` or `fake-thread-foreign-ref`). On 15.09. a bare "Re:" with no content was categorised `personal` and got 0.72 points *deducted*, while Rspamd alone already stood at 7.98. The discount falls away; no surcharge is added and nothing becomes rejectable |
| `MAX_PHISHING_POINTS` | `10.0` | Max score for `phishing`/`fraud`/`spam`/`pharma`/`clickbait` - deliberately kept **below** Rspamd's reject threshold (15) so the AI's own contribution can never reject a mail by itself |
| `REJECT_THRESHOLD` | `15.0` | Rspamd's own reject action threshold, mirrored here so the checker can reason about it |
| `MAX_TOTAL_DEFAULT` | `12.0` | Total-score ceiling for `newsletter`/`marketing` and, absent a reject path, `clickbait`/`spam`/`pharma`/`phishing`/`fraud` |
| `MAX_TOTAL_TRANSACTIONAL` | `8.0` | Total-score ceiling for `legitimate`/`transactional`/`personal` - may land in junk, never rejected (unless the category override applies, see above) |
| `MAX_TOTAL_REJECTABLE` | `18.0` | Total-score ceiling once a mail qualifies for one of the two reject paths |
| `AI_MAY_REJECT` | `true` | `false` runs the same logic in shadow mode: every candidate is still logged as "Would reject", but capped below the threshold instead of actually crossing it |
| `REJECT_FLOOR` | `16.0` | Floor applied once the evidence path fires - guarantees the total clears `REJECT_THRESHOLD` rather than relying on the usual probability/confidence curve, which tops out around two thirds of the budget |
| `JUNK_FLOOR` | `8.0` | Floor applied whenever a rejectable category is confidently assigned (>= 0.80) with no trust signal, independent of any reject path - stops Rspamd credit for clean infrastructure (SPF/DKIM, an aged domain) from diluting a confident spam verdict back below the junk line. Must be **at or above** your Rspamd `add_header` threshold (`data/conf/rspamd/local.d/actions.conf`), otherwise it guarantees nothing. The points needed are rounded **up** to two decimals: the returned score is rounded to two decimals on the way out, and a floor that aims exactly at its own target misses it by the rounding remainder - on 16.09. a mail landed on 7.9976 against a threshold of 8 and stayed in the inbox, while the log showed `total_score: 8` because that is rounded too. Rounding up is not enough either: on 18.10. Rspamd -1.61 plus 9.61 gave 7.9999999999999991 in floating point, Rspamd chose `greylist` instead of `add header` and the mail arrived without a spam header. `pointsToReach()` therefore checks the same addition Rspamd does and adds a cent where needed |
| `TRANSACTIONAL_GUARD_MAX_TOTAL` | `7.99` | Maximum total attributable to Rspamd plus a positive AI contribution when the narrow transactional consistency guard fires. It sits below `JUNK_FLOOR`; Rspamd's own score is never subtracted or whitelisted |
| `RSPAMD_CONCUR_SCORE` | `10.0` | Rspamd's own score at or above this counts as the `rspamd-concurs` strong-evidence class |
| `ESTABLISHED_DOMAIN_REJECT_GUARD_RANK` | `100000` | A strongly authenticated sender with a global Majestic rank of 100,000 or better (numerically `<= 100000`) is not SMTP-rejected on a lone `foreign-domain` brand mismatch. This is not a Ham/marketing allowance: junk scoring stays unchanged, and a second strong signal or typosquat disables the guard. Also used by `listConcurRejectGuard()`: a strongly authenticated list mail (List-Unsubscribe or List-Id) whose registrable domain ranks this high, with `rspamd-concurs` as the **only** strong evidence, goes to junk and is never rejected (`list_concur_guard: true` in stats.log). Reason: after a user moves such mail to junk, Mailcow trains Rspamd on it *and* the model sees `server-junked-sender` - one click counted twice, and it means "unwanted", not "fraud". 06.12.: genuine trip.com newsletter, Rspamd 12.01, model spam 0.90 |
| `AI_CONFIDENT_REJECT` | `true` | Enables the second reject path (see above) - the model very confident and scoring high on its own, no structural evidence needed |
| `AI_CONFIDENT_CONFIDENCE` | `0.90` | Minimum model confidence for the AI-confident path |
| `AI_CONFIDENT_SCORE` | `7.0` | Minimum un-capped model score for the AI-confident path |
| `AI_CONFIDENT_TOTAL` | `15.5` | Target total for the AI-confident path - since the AI's own contribution is capped at `MAX_PHISHING_POINTS` (10), Rspamd must independently supply the rest |
| `BRAND_DOMAINS_FILE` | `brand_domains.txt` next to the script | The generated Majestic-Million brand list (see below); absent means the checker silently falls back to the hand-curated list only |
| `LOG_SUBJECT` | `true` | Write the subject line to stats.log. Needed to judge a verdict after the fact; kept 30 days, root-only |
| `PROMPT_BODY_CHARS` | `3000` | How much of the visible mail text the model sees. Since 12.11. this is head *and* tail (`promptExcerpt()`), and the text is what the recipient reads (`visibleText()`): until then `strip_tags()` left the contents of `<style>` in place, so for HTML-only newsletters the model was partly reading CSS, and anything after character 3000 was invisible |
| `ATTACHMENT_CODE_CHARS` | `3000` | How much of the attachment skeleton the model sees. See [Attachments with active content](#attachments-with-active-content) |
| `CAMPAIGN_WINDOW_HOURS` / `CAMPAIGN_MIN_SENDERS` / `CAMPAIGN_MIN_MAILBOXES` | `48` / `3` / `3` | See [Campaigns](#campaigns-the-same-text-from-many-senders) |
| `OFFER_TYPE_RULES` | `true` | Use the model's `offer_type`/`mass_mailing` answers for the junk floor. See [Offer type and mass mailing](#offer-type-and-mass-mailing-offer_type_rules) |
| `VERDICT_CACHE_HOURS` | `24` | How long a model answer is reused for an identical mail; `0` disables. The same mailing to twenty mailboxes used to be twenty calls, and not always twenty identical answers (on 19.09. one Alfahosting mail got `transactional` and `spam` within eleven minutes). Cached is the model's answer, never the score: that is recomputed per mail from Rspamd's score, the recipient's feedback and the evidence. The key is a hash of what the model would see (minus the Rspamd score line), the model and this file's modification time, so an update or model change empties it. The file `data/logs/ai-checker/verdict_cache.sqlite` holds hash, verdict and time - no sender, recipient or mail text. A hit shows as `analysis_source: ai-cache` in `stats.log` and costs no budget |
| `RELATIONSHIP_MODE` | `on` | `off` / `shadow` / `on`, set via `AI_FILTER_RELATIONSHIP_MODE`. See [Recipient relationship](#recipient-relationship-ai-filter-feedbacksh-relationshipsqlite) |
| `FEEDBACK_SCOPE` | `server` | `server`: the newest decision of any user applies to all mailboxes, a user's own decision first. `mailbox`: only for the mailbox that decided. Set via `AI_FILTER_FEEDBACK_SCOPE`. See [Whose decision counts](#whose-decision-counts-feedback_scope) |
| `FEEDBACK_MAX_AGE_DAYS` | `180` | How long a recipient's rescue/junk decision stays valid |
| `HISTORY_MIN_INBOX` / `HISTORY_MIN_DAYS` | `3` / `21` | When a list counts as established for a recipient |
| `LOG_MAIL_CONTENT` | `false` | Write a body excerpt as well. Far more revealing than a subject and not needed for review - debugging only |
| `LOG_FILE_MODE` | `0600` | Permissions for newly created log files |

**Note:** The API is OpenAI-compatible. Other GDPR-compliant providers with the same API format should work, but only IONOS is officially tested.

There are no operation modes, philosophy settings or probability/confidence
thresholds anymore - the AI never decides reject/quarantine/pass itself, it
only contributes a score, and Rspamd's own metric/action thresholds (the
same ones that apply to every other Rspamd rule) make that call. To make the
filter more or less aggressive overall, tune Rspamd's action thresholds, or
lower/raise `MAX_SPAM_POINTS` / `MAX_PHISHING_POINTS` here.

## Reinstalling from scratch

`install.sh --upgrade` deliberately preserves your configuration. To pull
every component up to the version shipped in this repo instead:

```bash
sudo ./install.sh --reinstall
```

Kept: your API key (read out of the deployed script), `trusted_sender_profiles.json`,
`brand_domains.txt` (rebuilt only if under 1000 entries), `ai-filter-tlds.map`,
`ai-filter-whitelist.map` and `greylisting.conf`. Overwritten: `ai-filter-settings.lua`, the `ai_filter`
block in `groups.conf`, `docker-compose.override.yml`, and all PHP/Lua/script
files. Every overwritten file is backed up first. Other groups in
`groups.conf` and other services in the override file are not touched.

## Categories and how hard each may be treated

The AI picks exactly one category, and that choice decides the ceiling on
the **total** score - Rspamd's own points plus the filter's contribution.
Expressing the limit as a total rather than as a point budget is what makes
the category cap an actual guarantee instead of an estimate. The cap is
lifted only by `$categoryOverride` (an operator reject rule, or brand
impersonation plus a second strong signal) and by the AI-confident path.

| Category | Total capped at | May be rejected |
|---|---|---|
| `legitimate`, `transactional`, `personal` | `MAX_TOTAL_TRANSACTIONAL` (8) | only via the category override: an operator reject rule, or brand impersonation plus a second strong signal. See [Two paths to the reject threshold](#two-paths-to-the-reject-threshold) |
| `newsletter`, `marketing` | `MAX_TOTAL_DEFAULT` (12) | same as above - `$categoryOverride` is not restricted to the other three, so an operator rule reaches these too |
| `clickbait`, `spam`, `pharma`, `phishing`, `fraud` | `MAX_TOTAL_DEFAULT` (12), or `MAX_TOTAL_REJECTABLE` (18) once a reject path fires | via the evidence path or the AI-confident path |

Nothing reaches the reject threshold on category or model confidence alone -
see [Two paths to the reject threshold](#two-paths-to-the-reject-threshold)
above for exactly what else has to hold. What supplies the independent second
opinion differs by path: the **AI-confident path** needs Rspamd's own score to
carry roughly 5.5 of the points, so Rspamd has to agree numerically. The
**evidence path** does not - its floor targets the total and clears the
threshold even from a negative Rspamd score, because there the independent
source is the structural evidence itself (a blocklist hit, an executable
attachment, an operator rule). Either way a single wrong model verdict cannot
discard mail on its own.

**`AI_MAY_REJECT` controls whether that actually happens.** Either way every
qualifying mail is written to `errors.log`: as `Reject allowed` when armed,
as `Would reject (shadow mode)` when not, with the category, the confidence,
the structural evidence and the resulting total.

Read that log. A rejected mail leaves no other trace - it reaches no mailbox
and no quarantine anyone opens daily, and the only party who notices is the
sender, who gets a bounce. Automated senders do not notice at all.

Setting it to `false` first and reading a week or two of `Would reject`
entries is the cautious path:

```bash
grep -E "Reject allowed|Would reject" data/logs/ai-checker/errors.log | jq -r \
  '"\(.timestamp) \(.context.category) \(.context.total_score) \(.context.from) \(.context.evidence|join(","))"'
```

`stats.log` carries `evidence` and `reject_eligible` per mail for the same
purpose.

### `struct_flags` vs. `red_flags`

They look alike and mean opposite things, which cost two analyses on 15.09.:

- **`red_flags`** is what the **model** wrote. It is free text - the model may
  use a name from the prompt's vocabulary, or invent one.
- **`struct_flags`** (since 16.09.) is what **our own code** found -
  `structuralSignals()`, the same data that feeds `evidence`.

On 15.09. three mails carried `fake-thread` in `red_flags` while
`fakeThreadClaim()` returned false for all three: the model had seen the
"Re:" in the subject, our code had seen a real `In-Reply-To` header. Same
name, opposite meaning. A finding only carries weight when it is in
`struct_flags`/`evidence`.

`real_conversation` (since 16.09.) records the `partOfRealConversation()`
verdict. That single gate decides `rejectEligible`, `confidentReject` **and**
the junk floor at once, and it was previously invisible after the fact.
`claimed_thread` (since 12.11.) is the weaker sibling: an unproven reference
to one of our domains, which blocks the two reject paths only.

## Trusted sender profiles

Built-in profiles (DHL, DPD, Hermes, UPS, GLS, Shop-Apotheke, DocMorris,
Amazon, PayPal, Telekom, Vodafone, sipgate, fonial) let a mail skip the AI
call entirely when:
- the sender domain (From, MIME-From, SMTP-From, Return-Path or Message-Id) matches the profile, AND
- SPF/DKIM/DMARC auth is strong, AND
- Reply-To, Return-Path, Message-Id and every link domain also belong to the profile, AND
- there are no dangerous attachments, URL shorteners, or detected brand impersonation

To add your own (business partners, internal tools, ...), copy
`trusted_sender_profiles.json.example` next to `ai-mail-checker.php` and
rename it to `trusted_sender_profiles.json`:

```json
{
  "my-partner": {
    "kind": "business-partner",
    "domains": ["partner-domain.example"],
    "url_domains": ["partner-domain.example"],
    "brands": ["my partner"]
  }
}
```

Using the key of a built-in profile (e.g. `"dhl"`) merges your `domains` /
`url_domains` / `brands` into the existing one instead of replacing it.

A profile match alone is not a bypass - it only enables the local auto-pass
*if* auth and header/link alignment also check out. A mismatched profile
(e.g. a mail claiming to be DHL from a domain not in the profile) still goes
to the AI, with that mismatch passed along as a risk flag.

## Brand impersonation detection

Independent of the trusted-sender profiles, the checker maintains a small
hand-curated list of frequently-impersonated brands (PayPal, Amazon, banks,
shippers, Microsoft, Apple, ...) and checks only the From display-name and
address (never the body - mentioning a brand in the text is normal) for a
claimed brand whose domain doesn't match:
- **Typosquat** (edit distance <= 2, e.g. `booking.co` vs `booking.com`) adds a large fixed score and blocks the AI from rescuing the mail into ham
- **Foreign domain** (brand named, domain unrelated) adds a smaller fixed score and is passed to the AI as a strong phishing signal

Known parent/subsidiary relationships used only to authorize a brand claim
are kept separate from `verified-brand`. For example, `telefonica.com` may
legitimately claim o2 **when the sender is strongly authenticated**, but does
not receive o2's general trust protection; authentic but unwanted Telefónica
marketing remains scoreable as such. A spoofed, unauthenticated
`telefonica.com` From-address receives no alias exception.

There is also a narrow reject guard for omissions in this necessarily
incomplete relationship data. If `foreign-domain` is the **only** strong
evidence, the sender is strongly authenticated, and its exact From-domain
ranks within the Majestic Top 100,000, the mail keeps its phishing score and
junk floor but is not irreversibly rejected. A second strong signal
(`url-on-blocklist`, dangerous attachment, `rspamd-concurs`, etc.) removes the
guard. Parent-domain fallback is deliberately not accepted here, so an
attacker-controlled subdomain cannot inherit a hosting platform's rank.
Typosquats never receive the guard.

This is the *list* path from [Brand impersonation: three paths](#brand-impersonation-three-paths)
above - see there for the generated Majestic-Million list, the federated-brand
exclusion, and the weaker list-free fallback.

## URL reputation from Rspamd

Stock mailcow already queries Spamhaus DBL, SURBL, URIBL, OpenPhish and
PhishTank for every mail, plus the SpamEatingMonkey zone that flags domains
first seen within ~15 days. The filter reads those results and passes them
on as risk flags - no extra lookups, no additional service, nothing to
configure.

| Flag | Meaning | Weight in the decision |
|---|---|---|
| `url-blacklisted` | Link domain on a malware/spam blocklist | Strong. Also blocks the trusted-sender auto-pass |
| `url-known-phishing` | Link on OpenPhish/PhishTank, or Rspamd's phishing module fired (link text shows a different domain than the target) - see below | Strong. Also blocks the auto-pass |
| `url-fresh-domain` | Link domain is only days old | Weak on its own - every legitimate domain is new once. Strong **combined** with a claimed brand, a login prompt or a payment request |
| `url-suspect-listing` | Weak listing (grey/redirector) | Hint only |

Rspamd's `PHISHING` symbol only says that a link's text shows a different
domain than its target. That is the classic phishing trick ("paypal.com" in
the text, something else behind it), but also everyday tracking and
redirects. It counts like a blocklist hit, with one exception
(`linkTextMismatchCounts()`): the sender passes DMARC and every
text/target pair reported by Rspamd contains the sender's own registrable
domain - an organisation showing its own short domain and linking to its own
long one is not impersonating anyone. Without DMARC, without the pairs, or as
soon as one pair does not involve the sender's domain, it still counts. Since
14.10.; before that a bar association's seminar invitation was rejected over
`PHISHING(rak-m.de->rak-muenchen.de)`.

The point is the combination. A blocklist cannot know that the sender claims
to be PayPal; the brand check cannot know that the linked domain was
registered four days ago. Together they are near enough conclusive, and that
join is what the AI is given.

If you want to see whether these lists are actually answering on your server:

```bash
docker compose exec unbound-mailcow dig +short test.uribl.com.multi.uribl.com
#   expected: 127.0.0.x   |   empty = queries are not getting through
docker compose exec rspamd-mailcow rspamc counters | grep -iE 'blocked|_fail'
#   any non-zero *_BLOCKED / *_FAIL counter means your resolver is being refused
```

## Sender whitelist (ai-filter-whitelist.sh)

`/opt/mailcow-dockerized/data/conf/rspamd/lua/ai-filter-whitelist.map`,
managed with `ai-filter-whitelist.sh`. One entry per line: a domain (also
covers its subdomains) or a single address; everything after `#` is a comment.
The Lua module re-reads the file every 60 seconds - no restart.

An entry is a **delivery promise**. When it applies, the Lua module sets
Rspamd's action to `no action` (`task:set_pre_result`), so neither Rspamd's
own score, nor the AI, nor a lower per-mailbox threshold can move the mail to
junk, greylist or reject it. The symbol `AI_WHITELIST` (weight 0) marks such
mail. If another module has already set an action (antivirus, ratelimit), it
is left alone.

### When an entry applies

1. The **From header** matches: same address, or the domain equals the entry
   or is a subdomain of it.
2. The sender is **authenticated for that domain**: `DMARC_POLICY_ALLOW`; a
   DMARC failure rules it out. Without a DMARC policy, an `R_DKIM_ALLOW`
   signature for the From domain (or a parent/sub domain of it) or
   `R_SPF_ALLOW` with an envelope domain aligned the same way is enough.
   Sibling subdomains do not count - stricter than DMARC's relaxed alignment.

If 1 holds and 2 does not, the mail is filtered normally and logged as
`whitelist_verdict: auth-failed`. Mail forwarded through a mailing list that
breaks DKIM ends up here.

### What breaks the promise

`whitelistAbuse()` in the checker. Each of these alone:

| Reason | Source |
|---|---|
| `virus` | `CLAM_VIRUS` |
| `malicious-url` | phishing/malware lists only: `DBL_PHISH`, `DBL_MALWARE`, `DBL_BOTNET`, the `DBL_ABUSE_*` variants, `PH_SURBL_MULTI`, `MW_SURBL_MULTI`, `PHISHED_OPENPHISH`, `PHISHED_PHISHTANK` |
| `dangerous-attachment` | executable extensions from `findDangerousAttachments()`; a suspiciously named ZIP does **not** count alone |

Otherwise only the combination `ai-<category>+<signals>`: category `phishing`
or `fraud` with confidence >= `AI_CONFIDENT_CONFIDENCE` (0.90) **and** at least
one of `hijacked-reply-to`, `reply-to-unrelated-domain`,
`reply-to-freemail-swap`, `brand-impersonation`, `brand-linked-not-sender`,
`brand-claim-vs-known-domain`, `free-hosting-link`,
`cloud-storage-only-links`, `url-on-blocklist`, `url-shortener`,
`url-fresh-domain`, `zip-suspicious-name` (`whitelistAbuseCompanions()`).

Deliberately left out: everything that means "we don't know this sender"
(`fake-thread`, `role-name-on-freemail`, `undisclosed-recipient`,
`rspamd-concurs`, ...) - this sender we do know, and for it a high Rspamd
score is the false positive rather than the evidence. `brand-claim-mismatch`
comes from the model's own output and would not be a second source.
Probation (`probationEvidence()`) does not apply here: these signals only
suspend the promise, the normal rules then decide.

When the promise is suspended, the mail is scored exactly as if the sender
were not on the list - junk floor, reject paths and their gates included.

### Without a verdict from the checker

Timeout, HTTP error, unparsable answer or an exhausted budget: the mail is
delivered unless Rspamd itself has `virus` or `malicious-url`. A provider
outage must not cost whitelisted mail. The AI is also called above
`skip_score_above` for whitelisted senders - that score is usually the very
false positive the entry is for.

### Log and report

`stats.log` gets `whitelist` (the entry; an address is shortened like
`from`), `whitelist_verdict` (`deliver`, `abuse`, `auth-failed`) and
`whitelist_abuse`. On `deliver` the logged `ai_score` is 0 and `ai_score_raw`
holds what the filter would have added. `ai-filter-report.sh` has three
groups: promise suspended, entry matched an unauthenticated sender, and
delivered although the AI saw fraud/phishing.

### mailcow's own whitelist

Entries in mailcow's spam filter whitelist get a huge negative Rspamd score;
such mail falls below `skip_score_below` and never reaches this filter.
`ai-filter-whitelist.sh mailcow` lists them (read-only, table `filterconf`),
`--import` copies them here. mailcow's list is never changed - delete the
entries in the mailcow UI after importing, otherwise mailcow still wins.
Note that mailcow entries are per mailbox/domain, ours apply server-wide.

## ai-filter-settings.lua

`/opt/mailcow-dockerized/data/conf/rspamd/lua/ai-filter-settings.lua`

| Setting | Default | Description |
|---|---|---|
| `checker_url` | `http://ai-checker:8080/ai-mail-checker.php` | Where Rspamd sends the mail context |
| `skip_score_above` | `15.0` | Skip the AI call if Rspamd already rejects on its own score. Keep this **at** the reject threshold, never below - see below |
| `skip_score_below` | `-10.0` | Skip the AI call if Rspamd's score is already this low. Since 19.10. learned ham symbols (`BAYES_HAM`, `LOCAL_FUZZY_WHITE`, `FUZZY_WHITE`, `NEURAL_HAM*`) do not count towards this: they come from users moving mail out of junk, and mistrained mail is exactly what the AI should cross-check. On 16.10. a lawyers-network solicitation arrived at -11.75, of which -9.84 was learned ham. Rspamd's own score is unchanged; a skip-override is logged as `below skip threshold only through learned ham` |
| `http_timeout` | `22.0` | HTTP timeout for the checker call. Must stay below Rspamd's `task_timeout` (25 s on mailcow) |
| `log_only_mode` | `false` | Still calls the checker and logs the result, but never applies the score |
| `whitelist_domains` | `{}` | Sender domains that skip the AI call entirely (Lua table) - no delivery promise |
| `whitelist_senders` | `{}` | Sender addresses that skip the AI call entirely (Lua table) - no delivery promise |

Example:
```lua
whitelist_domains = {'trusted-partner.de', 'internal.local'},
whitelist_senders = {'noreply@bank.de', 'cron@server.local'},
```

**Note:** Whitelisted senders skip analysis entirely, including the local
trusted-sender/impersonation checks. Prefer `trusted_sender_profiles.json`
for anything where you still want brand-impersonation protection; use the
Lua whitelist only for sources you fully trust and want to save API calls on.
These two lists do not promise delivery - Rspamd's own score still decides.
For that, use [`ai-filter-whitelist.sh`](#sender-whitelist-ai-filter-whitelistsh);
a sender on that list ignores these two.

## Performance / cost tuning

### Reduce API Calls
Tighten the score range in `ai-filter-settings.lua` - but only at the **lower**
end:
```lua
skip_score_below = -5.0,  -- was -10.0
```
`skip_score_above` is the one value **not** to lower. Anything below the reject
threshold opens a dead band in which the AI is skipped as "already decided"
while nothing actually rejects, and the mail is delivered with a spam header.
That band swallows exactly the most suspicious mail: the closer to the
threshold, the less scrutiny. It cost us two cases - 14.70 on 11.09. and 14.85
on 13.09., the latter from a domain listed on Spamhaus DBL *and* SURBL, which
the AI call would very likely have turned into a rejection via
`url-on-blocklist`. If you raise the reject threshold, raise this with it.
Or add more entries to `trusted_sender_profiles.json` so more of your regular
mail (order confirmations, shipping notices, ...) gets a local auto-pass.

### Reduce Costs
- Lower `MONTHLY_BUDGET_EUR` in `ai-mail-checker.php`
- Tighten the score range above (fewer emails analyzed)
- The body is already cut to 3000 chars before it's sent to the AI (`PROMPT_BODY_CHARS`): the visible text only - no markup, stylesheet or script - three quarters from the start and one quarter from the end, with long tracking links shortened to their host

### Improve Detection
- Lower `MAX_SPAM_POINTS` / `MAX_PHISHING_POINTS` if too aggressive, raise them if too much gets through
- Add your legitimate high-volume senders to `trusted_sender_profiles.json` to reduce noise and API cost
- Tune Rspamd's own action thresholds - they now fully control the final decision


### Conflicting invoice identity and hidden links

A model classification of `transactional` does not override a detected
`brand-linked-not-sender` or `brand-claim-vs-known-domain` conflict: these
signals suppress negative AI points. If the subject also identifies an
invoice (`Rechnung…` or `invoice…`) and a URL shortener is present, the
combined score is raised to `JUNK_FLOOR`, including when the model mislabels
the message as legitimate. This local floor does not itself authorize a
reject. Verified brands, matched sender profiles, and real conversations
are excluded from the invoice floor. The model category stays visible and
the returned reason identifies the local floor.

The `ai-confident` path qualifies only when Rspamd's score plus the category
point budget can reach `AI_CONFIDENT_TOTAL`. Below that boundary,
`reject_eligible` is false and `reject_path` is empty; the normal phishing
junk floor still applies. This does not increase the model's reject budget.


### Replies without thread headers

`fake-thread` remains a diagnostic hint for reply-like subjects or quoted
messages with missing `In-Reply-To` and `References`. Missing headers do
not prove that the conversation is fabricated; manually composed replies
and case-management systems can omit them. This hint is no longer strong
rejection evidence. Independent evidence and the guarded AI-confident path
still apply. A model spam classification may still place such mail in junk;
this change does not declare the message legitimate.

The prompt also distinguishes ordinary disputes and payment claims sent to
an adviser from attacks against the recipient. A company mentioned in a
case is not necessarily the claimed sender, and a private email provider
alone does not establish impersonation.
