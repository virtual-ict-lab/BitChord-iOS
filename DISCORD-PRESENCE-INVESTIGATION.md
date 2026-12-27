# Discord presence investigation — 2026-11-13

> Historical notes for builds 18–20. The current app remembers approval after
> the first successful activation in Settings → Account & Integrations → Discord.
> Rich Presence reconnects at launch while enabled. Switching it off preserves
> approval and card settings. Removing the saved sign-in clears approval and
> reports Keychain failures. A legacy switch alone does not authorize sharing.
> This unofficial personal-account integration carries an
> [account suspension risk](https://support.discord.com/hc/en-us/articles/115002192352-Automated-User-Accounts-Self-Bots).
> Current lifecycle tests use an offline socket fixture.

## Resolution in build 20

USB diagnostics from build 19 showed repeated HELLO followed by receive error 40,
without READY. The scoped iPhone system log confirmed NSPOSIXErrorDomain Code=40,
Message too long. Every replacement socket now sets a bounded 16 MiB receive limit
before resume. Large text/binary READY regressions fail before this change and pass
afterward; all 36 Swift checks pass. Codemagic built the IPA, Sideloadly installed it,
and the user confirmed build 20 displays the Discord activity correctly.

## Initial build 19 source investigation (historical)

The following records the earlier source-review stage, before the builds and device
diagnosis above; its device/build limitations describe that earlier stage only.

Reported: build 18 is installed; no Discord activity appears even during foreground playback.
That excludes a background-only explanation. The exact failing stage on the user's device
is not yet known: there is no runtime gateway log for that session.

## Confirmed code defects and bounded corrections

- Login validates `/users/@me`, not the gateway. The settings card previously said
  “Sharing” from a stored username/token even after a fatal gateway rejection.
  It now observes the actual connection lifecycle, without claiming public visibility.
- WebSocket send completion errors were discarded. They now retire the failed socket
  and enter the existing bounded-backoff reconnect path. Generation checks reject
  delayed errors from replaced connections. Queued presence survives reconnects.
- JSON binary WebSocket messages were ignored. UTF-8 JSON in either frame type is accepted.
- The user-gateway button labels lacked corresponding `metadata.button_urls`.
  Labels and destinations now stay aligned; local tracks omit the YouTube song button.
  The application ID is always present, including when both buttons are hidden.
- Manual string escaping left control characters unescaped. JSON serialization now
  escapes strings; button labels are limited to 32 UTF-16 code units without splitting
  a surrogate pair, and empty template expansions use a default label.

The Kizzy source confirms that this user-gateway implementation uses label strings plus
`metadata.button_urls`, unlike local RPC button objects:

- https://github.com/dead8309/Kizzy/blob/master/gateway/src/main/java/kizzy/gateway/entities/presence/Activity.kt
- https://github.com/dead8309/Kizzy/blob/master/gateway/src/main/java/kizzy/gateway/entities/presence/Metadata.kt
- https://github.com/dead8309/Kizzy/blob/master/data/src/main/java/com/my/kizzy/data/rpc/KizzyRPC.kt

These fixes address demonstrable defects, not proof that one caused this particular incident.
No speculative change to IDENTIFY capabilities or authentication was made.

## Diagnostics

Existing diagnostic reports now include the gateway state, whether a presence send completed,
and the last failure category/number. Bounded event logs record connection, HELLO, READY,
send completion, reconnect and fatal close. They exclude tokens, raw payloads, account names,
close-reason text, and error descriptions/userInfo. A completed send is transport evidence,
not an acknowledgement of public display by Discord.

## Verification and limits

- `scripts/check-playlist-discord.py`: actual production Swift gateway/controller logic
  with offline transport/settings fixtures; includes binary READY, send failure,
  stale completion, authentication rejection and diagnostics tests, plus prior regressions.
- `scripts/check-discord-payload.ps1`: production Kotlin payload methods compiled with local
  Gradle Kotlin libraries; HTTP login excluded, settings stubbed, wall clock adapted to JVM.
  Tests cover button URL alignment, hidden buttons, control characters, label limits and local tracks.
- Regression tests failed before their corresponding fixes and passed afterward.
- Final result: 30 Swift checks and 7 Kotlin checks passed; the three changed Swift
  production files also passed syntax parsing. These are not an Apple SDK build.
- Herdr OpenCode `opencode/glm-5.3-flash-free` reviewed the change and the final label
  fix with no actionable regression reported. Remaining test limitations include real
  WebSocket delegates, heartbeat/reconnect timing, and actual Discord acceptance.
- No iOS build, new IPA, live Discord login, or on-device validation performed for this change.
- No GitHub Actions, cloud build, signing credential access or external publication performed.

After a future IPA is installed: play with the app foreground, inspect Settings → Discord,
then export the existing diagnostic report if the activity is absent. HELLO without READY,
fatal close 4004, repeated send/receive errors, and READY plus completed sends distinguish
different failure stages. If transport succeeds, check Discord activity-sharing preferences
and visibility from another account; transport success alone does not establish that result.
