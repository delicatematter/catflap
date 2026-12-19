# GitHub scheduler

Code: `GitHubScheduler.swift`, `GitHubAPI.swift`, `Keychain.swift`, `setup/actions-runner.sh`. Tests run against a stand-in on loopback (`StandInGitHub.swift`); no test calls GitHub. The owner's steps: [docs/github.md](../github.md).

### Plain HTTPS calls, no client
**Chose:** the calls GitHub's own scale set client makes, written with `URLSession` in the core's process. No library, helper binary or new package.
**Over:** GitHub's Go client, or the `gh` tool.

### The calls
Checked against github.com/actions/scaleset at f7a32d45 (2026-12-16). `api` is `https://api.github.com`. `AS` is the Actions service address from call 2; every `AS` call adds `api-version=6.0-preview`. "Source only": in no GitHub documentation, only in that client's source.

| # | Call | For | Token | Written down |
|---|---|---|---|---|
| 1 | `POST api/orgs/{org}/actions/runners/registration-token` | A registration token | the owner's | REST docs; `client.go:907`, path `client.go:1078` |
| 2 | `POST api/actions/runner-registration`, `{url, runner_event: register}` | The AS address and an admin token. Retried on 401 and 403 | `RemoteAuth` registration token | source only, `client.go:1008` |
| 3 | `GET AS/_apis/runtime/runnerscalesets?runnerGroupId=1&name=N` | Find the scale set | admin | source only, `client.go:431` |
| 4 | `POST AS/_apis/runtime/runnerscalesets` | Create it: name, label = name, runner updates off | admin | source only, `client.go:585` |
| 5 | `POST AS/.../{id}/sessions`, `{ownerName}` | Open the message session: queue address and queue token | admin | source only, `session_client.go:44` |
| 6 | `GET queue[?lastMessageId=N]`, header `X-ScaleSetMaxCapacity` | Long poll: held about 50 s, 202 when nothing came | queue | source only, `session_client.go:147` |
| 7 | `DELETE queue/{messageId}` | Acknowledge a handled message | queue | source only, `session_client.go:219` |
| 8 | `POST AS/.../{id}/acquirejobs`, `[runnerRequestId]` | Claim one job | queue | source only, `session_client.go:282` |
| 9 | `POST AS/.../{id}/generatejitconfig`, `{name, workFolder}` | A one-job config for a new runner name | admin | source only, `client.go:780` |
| 10 | `PATCH AS/.../{id}/sessions/{sessionId}` | A new queue token after a 401 | admin | source only, `session_client.go:81` |
| 11 | `DELETE AS/.../{id}/sessions/{sessionId}` | Close the session at shutdown | admin | source only, `session_client.go:74` |

Not used: runner groups (the default group is id 1, as in the client's example), deleting the scale set, removing runners, GitHub App tokens.

### Most of it is public preview
**Chose:** calls 2 to 11 although only call 1 is documented. The client's README says "Public Preview".
**Over:** the documented REST call for a one-job config, which gives no signal that a job waits without polling.
**Because:** Catflap does not poll GitHub every few seconds for job updates. GitHub's ARC uses this client as its only API client.
**Given up:** if GitHub changes a path, a field or the version string, the scheduler logs the failing step with its HTTP status and retries with backoff. No job runs until the code follows. The VM, relay and check do not use these calls.

### A job is acquired only for a free slot
**Chose:** an available job is acquired only while the dispatcher waits for an offer and no assigned job waits for its runner. A job assigned to the scale set gets a fresh runner name and one one-job config: one offer per job. A job counts as assigned when the acquire answer names it or a `JobAssigned` message names it, whoever acquired it. A second assignment of a job that has a live runner adds nothing. `JobStarted` for our runner name and its job tells the core it started. `JobCompleted` tells it the job is over; a VM still running 30 s later is stopped. A `JobCompleted` with no runner name means GitHub took the assignment back, so that job's runner is stopped too, and the next `JobAssigned` gets a new one. Jobs seen with no free slot are remembered, at most 100.
**Over:** the client's way: boot as many runners as `statistics.totalAssignedJobs` says. And over the first build, which started a VM only on a `JobAssigned` for a job it had acquired.
**Because:** nothing GitHub sends may raise the cap ([invariant 5](../../INVARIANTS.md)); the dispatcher's slots bound every offer. GitHub's client never reads `JobAssigned`, and its README says to scale on the statistics, so waiting for that message could leave an acquired job with no runner. The first real job stayed queued that way, with no log line to say why. The capacity header sends the settings' cap, as advice to GitHub.
**Logs:** one line per batch (`github: 2 messages: JobAvailable 123, JobAssigned 123`), one per acquire and its result, one when a job waits and why (`github: job 123 waits: no VM slot`), and the session's statistics when it opens (`github: 1 job available at start, 0 assigned`).
**Revisit if:** a real run logs assigned jobs at start that never get a `JobAssigned`: then the statistics must start runners with no job id.

### GitHub is not trusted
**Chose:** every answer is cut off at 1 MiB before it is parsed; the largest known one is 50 job messages. Each call has a deadline. Redirects are refused; only HTTPS is called. Strings from GitHub are data: labels are cleaned, the session id must be a UUID, the config must be base64 of at most 64 KB. An unknown message type is acknowledged and ignored; a malformed one is logged without its body. Log lines name the step and status, never a URL, token or body.

### Tokens go only to listed hosts
**Chose:** the admin and queue tokens go only to a host ending in `.actions.githubusercontent.com`, on HTTPS port 443, with no user info. The service and queue addresses are checked when an answer names them, and every request is checked again before it is sent. A refused address ends that step with a log line naming the cleaned host. The owner's token goes only to `api.github.com`. Tests inject an allow list for the stand-in.
**Over:** any HTTPS host an answer names, which let a hostile answer send a token to `169.254.169.254` or any other host.
**Because:** this is the narrowest list the evidence supports. GitHub's self-hosted runner page lists `*.actions.githubusercontent.com` as the one Actions service host. The runner's source (`ConfigurationStore.cs`) treats that suffix as the hosted service, and its tests and network checks name `pipelines.`, `broker.` and `vstoken.` under it. The scale set client names no service host: its tests use `actions.example`. Found in review.
**Revisit if:** a real run logs "refused the host" for a GitHub host.

### A session conflict waits
**Chose:** a 409 on opening the session waits 5 s, doubling to 2 minutes. A dropped poll or an unreadable message waits 1 s, doubling to 1 minute, on the same session. Any other failure closes the session and opens a new one after the backoff. Only a poll that answers 200 or 202 with a readable body resets a backoff. Polls are at least 1 s apart, whatever GitHub answers. The owner's token is used at most once a minute, whatever the admin token's expiry says. Closing a session may use it once more, inside that minute.
**Over:** deleting the scale set to clear a stale session.
**Because:** what GitHub does with the session a crash left open is not known; the client has no code for it. A backoff reset on each new session kept a failing poll at 36 tries a minute; found in review.
**Revisit if:** a real crash shows the old session blocks a new one for long.

### At shutdown the session closes and the scale set stays
**Chose:** on a signal the session is closed, with 10 s to do it. The scale set is kept and found by name at the next start. A session left open blocks the next start, so the close may pass the once-a-minute floor.
**Over:** deleting it, as the client's example does.
**Because:** jobs queue while Catflap is off. It holds no runner and no VM. Decided while building; the coordinator agreed.

### One personal access token, in the login keychain
**Chose:** one fine-grained token, entered with `catflap credential set github` from stdin, never argv, the environment or a file. Kept as a generic password in the login keychain under `com.delicatematter.catflap`. It goes only to call 1; a VM gets only its one-job config. Made for the organization, "Self-hosted runners: Read and write", no repository. GitHub's fine-grained permission list gives exactly this for call 1. A scale set is for an organization only: the settings take its name, and the address is built from it.
**Over:** a GitHub App: a client ID, an installation id, a private key and one more call. Not built.
**Measured:** in the App Sandbox, an ad hoc signed app adds, reads and deletes its own login keychain item with no prompt. The data protection keychain refuses it (`errSecMissingEntitlement`): it needs a keychain access group, which needs a provisioning profile. An ad hoc signature is the binary's hash, so each new build is a new app to the keychain, and macOS prompts once after an update. The app reads the token off the main thread ([menubar.md](menubar.md)).
**Not confirmed without a live call:** that call 2 and the Actions service accept a token with only these permissions.

### The runner gets its config only through its environment input
**Chose:** `catflap-github-runner` decodes `CATFLAP_OFFER` into `ACTIONS_RUNNER_INPUT_JITCONFIG`, which the runner reads and clears. `dockerd` starts first, with neither variable in its environment. Then `run.sh` runs as `runner`. The VM powers off when the runner exits.
**Over:** `run.sh --jitconfig`, which puts the config in argv.
**Measured:** in a real VM with a stand-in config, no argv, no file under `/home/runner`, `/tmp` or `/var/log`, and no console line held the config. It stays in the runner process's environment block for the job's life. Without GitHub the runner gets as far as opening its session.
