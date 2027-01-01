# Behaviour cases

`behaviour-cases.json` is what every AdTo SDK must do, as cases each SDK runs against its own code
with the phone, the network and the clock faked. Flutter is the reference: the cases follow it.
The file and this README are the originals in `flutter_adto`; the other SDKs hold copies, byte for
byte, and check them in CI.

## Rules for a runner

1. **Nothing is skipped silently.** Check the whole file before running anything, native-only
   cases too. A step, field, matcher or value this README does not name is an error.
2. **Case by case, from nothing.** Each case runs once per platform in `platforms` (without it:
   `android` and `ios`), on an empty phone and with the default answers. A native runner runs only the
   cases that name its platform, and prints the rest. The fake phone has a device id and an app
   version, an empty pasteboard and no Apple Ads token.
3. **Time is virtual.** It stands still while steps run and moves only in `wait`. The case's clock
   starts at 12:00 UTC. No runner sleeps.
4. **A step ends when the SDK is at rest:** all work that needs neither time nor a delayed answer
   is done. Only then the next step runs. Do not use a fixed number of turns or a pause for it.
5. **Every surprise fails the case.** A call that throws without `"fails": true`, or does not throw
   with it; a request or a delivery no `expect` named by the end of the case, or a delivery not
   named before `close`. Background requests are the exception (see `requests`).
6. **`native_only`** cases need something Flutter and React Native cannot do; the value says what.
   Runners for those two do not run them, and print how many there are and which.
7. **Known differences** are a list in each SDK's own repository, printed on each run: case id, how
   the failure begins, why, and where in the code. The case still runs. The test fails when it
   passes, or fails in another way.

## The file

| Key | What it is |
|---|---|
| `format` | `1`. A runner refuses any other |
| `config` | `api_key`, `base_url`, `link_root_domain` for every start of the SDK; every other setting at its default |
| `setups` | Named sets of files. `installed`: registered two days ago, settings saved, already pinged today |
| `answers`, `referrers` | What the server and the stores answer when a case says nothing else |
| `cases` | The cases |

A case has `id`, `topic`, `about` (what must be true, in words), `source` (the tests it comes from,
`none: …` where there is none), `steps`, and optionally `platforms`, `native_only` and `start`:

| `start` | |
|---|---|
| `setup` | A name from `setups`. Without it the phone is empty: a first launch |
| `files` | Files as in the step `files`, on top of the setup |
| `answers`, `referrers` | As in the steps |
| `info_plist` | What the app's Info.plist has under `NSAdvertisingAttributionReportEndpoint` and `AttributionCopyEndpoint`. A key that is not named is not there; without `info_plist` neither is. Only iOS has them |
| `server_ahead` | How far the server's clock is ahead of the phone's (`"-5h"`: behind). Default: none |

A length of time is a whole number and `ms`, `s`, `m`, `h` or `d`; only offsets can be negative.

## Steps

A step is an object with one of these names.

| Step | What happens |
|---|---|
| `launch` | A process starts and the app starts the SDK. `config.enabled`: the setting (default true). `link`: the link that opened the app. `link_twice`: the system also hands it to whoever listens for links; a native runner hands it to the SDK once more through its second entry, the one for links that open the running app. `from_recents`: opened from the list of recent apps, with its old link. `background`: with no screen. `process: "other"`: a process that is not the app's main one |
| `close` | The process is killed: its timers and the answers on their way are gone, files stay. Nothing listens any more. A relaunch is `close`, then `launch` |
| `background`, `foreground` | The app leaves the screen, comes back. After a `background` launch, `foreground` is the first screen |
| `link` | A link opens the running app |
| `handle_url` | The app passes `url` to `handleUrl`; the result is kept as `as` |
| `initial_link` | The app asks for the launch link; the result is kept as `as` |
| `listen` | `links` or `installs`: a new listener with this name. Can come before `launch` |
| `set_enabled` | true or false |
| `identify` | `customer_id`, `name`, `email`, `phone`, `gender` (`female`, `male`), `sign_in_method` |
| `logout`, `flush` | The call |
| `track_event` | `name`, `data`, and `times`: that many calls in a row, not waiting for each other |
| `track_conversion` | `revenue` (a number, or `"NaN"`), `currency`, `event_name`, `transaction_id`, `store`, `transaction_type` |
| `wait` | Time passes, timer by timer. After each one the SDK comes to rest before the next. A timer due exactly at the end fires in this `wait`. With the app closed only the clock moves |
| `answers` | Replaces the answer of each path named; `null` removes the case's own answer, so the file's counts again |
| `referrers` | Replaces what the stores answer |
| `files` | Writes files, as if by another version or a damaged disk |
| `together` | A list of calls and links in one turn. The runner makes all of them before the SDK does any work, and the SDK comes to rest after the last. When the list starts with `launch`, the first screen comes after the last call, as with calls made in `Application.onCreate` |
| `expect` | Checks, below. No time passes |

`launch` and `set_enabled` can carry `"fails": true` beside them. Calls are started, not awaited: one
that still waits for time or an answer at the end of its step goes on.

### Files

By name, in the SDK's own folder. A native SDK keeps the same names and fields. A value is an object
(written as JSON), a list (one JSON object a line), or one of:

| | |
|---|---|
| `{"$text": "…"}` | Exactly this text |
| `{"$unreadable": true}` | Reading it fails; the SDK writing it, or a later `files`, makes it readable |
| `{"$write_fails": true}` | Writing it fails, also through a temporary file beside it, until `false` |

In them `{"$time": "-2d"}` is an ISO 8601 UTC time counted from now, `{"$day": "0d"}` the UTC day
(`YYYY-MM-DD`). Here and in `expect`, both count on the phone's clock, also when `server_ahead` is set.

### Answers

By path. The case's own answers come first, then the file's; in each the exact path, then a pattern
(`*` is one part of the path), then `*` alone. An answer is an object, or a list: one per request,
the last one repeated. The position in a list survives `close`; naming the path again starts its
list over.

| | |
|---|---|
| `status` | Default 200 |
| `body` | JSON. Without `body` or `wire`: the body the file's own answer has for that path |
| `wire` | The body in `test/fixtures/wire/<name>.json` |
| `headers` | On top of the ones below |
| `delay` | The answer takes this long. Without it, it comes at once, in the order of the requests |
| `offline` | No answer: the connection fails (not a timeout, not an unknown host), after `delay` |
| `checks_clock` | A request signed (`x-adto-timestamp`) over 30 minutes from the server's time gets 401 with `error.code` `stale_timestamp` |

Every answer carries `date` (the server's time when it leaves) and an `x-request-id`. The answer is
chosen when the request is made.

### Referrers

`stores`: by store (`google_play`, `huawei`, `samsung`, `xiaomi`, `vivo`), `status`, `referrer`,
`install_begin_ts` and `installer` (this store installed the app). `delay`: how long a read of them
takes. A store that is not named was not asked. Only Android reads them.

## What `expect` checks

| | |
|---|---|
| `requests` | Every request since the last `requests` or `all_requests`, in order. `send` is the method and the path, `body` and `headers` (lower case) what they must contain. Order counts among requests to the same method and path, not between different ones. Background requests (`GET /api/v1/sdk-config`, `POST /api/v1/device-ping`, `GET /api/v1/resolve/…`) count only when the list names that same method and path |
| `all_requests` | The same, with every background request too. `[]`: nothing at all was sent |
| `links` | By listener, every delivery since the last check: `url`, `slug`, `username`, `in_app`, `resolved` (its details came) |
| `installs` | By listener: `matched`, `install_id`, `claim` |
| `returned` | By name, what `handle_url` or `initial_link` returned, as in `links`; `null` for nothing |
| `enabled` | What the SDK answers when asked whether collection is on |
| `files` | By name: an object (the file contains it), a list (its lines, exactly that many; `[]` is also a file that is missing or empty), `{"$text": "…"}` or `{"$absent": true}` |
| `referrer_reads` | How often the stores were asked since `launch` |

An object must contain the fields named; others may be there. A list has exactly that many entries, in
that order. Any other value is equal. In a value's place can stand one of:

| | |
|---|---|
| `{"$absent": true}` | The field is not there; `null` is there |
| `{"$present": true}` | There, and not null |
| `{"$save": "a"}`, `{"$same": "a"}` | Remembers the value for the rest of the case; is the remembered one |
| `{"$not": x}` | There, and not `x` |
| `{"$count": 20}` | A list of 20 |
| `{"$time": "-4d"}` | A time (ISO 8601, or seconds since 1970) within 2 seconds of that offset: from when the request was sent, in a file from now |
| `{"$day": "0d"}` | That UTC day, from now |

## Adding a case

Say in `about` what must be true and name the test it comes from. Then break the rule in the SDK and see
the case fail; a case no broken rule can fail is not worth keeping. An SDK that keeps real times in
memory (Flutter's `DateTime.now()` cannot be replaced) sees them unchanged after a `wait`: check the
time of something recorded before a `wait` only after a relaunch.
