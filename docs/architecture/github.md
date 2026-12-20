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
| 6 | `GET queue[?lastMessageId=N]`, header `X-ScaleSetMaxCapacity` | Long poll: held about 50 s (GitHub's behavior), 202 when nothing came | queue | source only, `session_client.go:147` |
| 7 | `DELETE queue/{messageId}` | Acknowledge a handled message | queue | source only, `session_client.go:219` |
| 8 | `POST AS/.../{id}/acquirejobs`, `[runnerRequestId]` | Claim one job | queue | source only, `session_client.go:282` |
| 9 | `POST AS/.../{id}/generatejitconfig`, `{name, workFolder}` | A one-job config for a new runner name | admin | source only, `client.go:780` |
| 10 | `PATCH AS/.../{id}/sessions/{sessionId}` | A new queue token after a 401 | admin | source only, `session_client.go:81` |
| 11 | `DELETE AS/.../{id}/sessions/{sessionId}` | Close the session at shutdown | admin | source only, `session_client.go:74` |
| 12 | `DELETE AS/_apis/distributedtask/pools/0/agents/{runnerId}` | Remove a runner that took no job; the id is `runner.id` in call 9's answer | admin | source only, `client.go:881` |

Not used: runner groups (the default group is id 1, as in the client's example), deleting the scale set, GitHub App tokens.

### Most of it is public preview
**Chose:** calls 2 to 11 although only call 1 is documented. The client's README says "Public Preview".
**Over:** the documented REST call for a one-job config, which gives no signal that a job waits without polling.
**Because:** Catflap does not poll GitHub every few seconds for job updates. GitHub's ARC uses this client as its only API client.
**Given up:** if GitHub changes a path, a field or the version string, the scheduler logs the failing step with its HTTP status and retries with backoff. No job runs until the code follows. The VM, relay and check do not use these calls.

### The statistics are the demand
**Chose:** Catflap wants one runner per job assigned to the scale set, capped by the settings' most VMs. It reads `statistics.totalAssignedJobs` from the session when it opens and from each message. A runner of ours counts until its job completes, whether or not it has a job yet. So does a job a message named that waits for its runner, and the job being acquired. When the count is above them, Catflap starts the difference. Each runner gets a fresh name and its own one-job config, but only while the dispatcher has a free slot. A runner started this way has no job name: its row reads `Waiting for a job` until `JobStarted` names its job.
**Over:** starting a VM only when a message names a job. A job GitHub assigned before the session opened never gets such a message, so four real runs stayed queued for hours. Decided in issue 36.
**Because:** this is what GitHub's client does, checked against github.com/actions/scaleset at f7a32d45:

| | GitHub's client | Catflap |
|---|---|---|
| Field | `statistics.totalAssignedJobs`; its README says it counts running jobs too | the same |
| When read | the session's statistics before the first poll, then each message's (`listener.go:140`, `listener.go:169`) | the same; a session refresh keeps the last count |
| Cap | `min(maxRunners, minRunners + assigned)` (`examples/dockerscaleset/scaler.go:70`) | `min(most VMs, assigned)`; no idle runners |
| Counted as covered | every runner it started, idle or busy, until `JobCompleted` names it | the same, plus a named job that waits for its runner and the job being acquired |
| Too many runners | ignored: `JobCompleted` removes runners | the extra runners not yet asked for are dropped |
| Runner that gets no job | kept, idle; one that dies is never replaced; an empty poll starts nothing (`listener.go`, the `Scaler` doc) | stopped at the start limit, its registration removed (call 12). One that ended sooner gets a new runner at the next empty poll; one idle until the start limit gets none until a message |

**Logs:** `github: 4 assigned, starting 4`, or `github: 4 assigned, starting 2: VM limit 2`. A count that asks for nothing logs nothing.
**Not confirmed without a live call:** that a message always carries statistics. One without them leaves the count as it was.

### A job whose runner ended without it is counted again
**Chose:** when a runner ends without starting a job, the next poll that answers 202 runs the last statistics again, so the job, still assigned, gets a new runner. The session's statistics also start their runners at once, not after the first poll.
**Over:** counting only when a message comes.
**Because:** measured on 2026-12-19: GitHub sends no message while the jobs assigned to the scale set fill the capacity header. Four runners that exited without their jobs left four assigned jobs and a cap of 4, and a new run got no message and no VM for as long as Catflap ran. Cancelling one old run brought a message at once. The next empty poll, not the runner's end, so a runner that cannot take a job starts a VM about once a long poll, not once a second.
After 3 such counts with no message between, it stops until GitHub sends one, so a runner that can never take a job, as on a broken image, does not boot VMs all night.
A runner that sat idle until its start limit is not counted again. See the next entry.
**Logs:** `github: 1 assigned, starting 1 (a runner ended without a job)`, and once the bound is hit `github: runners ended without a job 3 times in a row; no new runner until GitHub sends a message`.
**Not confirmed:** in these batches every `runnerRequestId` was 0, so the log names no job; the statistics, not the ids, start the runners.

### A runner idle until its start limit holds the count
**Chose:** after a runner of ours sat idle until its start limit, the count starts no runner until GitHub sends a message. A message, or a new session, counts again.
**Over:** counting again at the next empty poll. After a stop by signal, two jobs stayed in progress on GitHub with no runner, and stayed in the count. At the next start, three runners timed out every 5 minutes and were started again, in a loop.
**Because:** GitHub gives any idle runner of the scale set any assigned job. A runner idle for 5 minutes means no job in the count could be taken. GitHub's client starts no more than this: it keeps an idle runner in its count, and an empty poll starts nothing. A job that a runner can take comes with a message, and that message starts runners.
**Given up:** while such jobs fill the VM cap, GitHub sends no message for a new job (measured 2026-12-19), so the new job waits until they end. GitHub's client waits the same way: its idle runners fill the same cap.
**Logs:** once, `github: a runner took no job before its start limit; no new runner until GitHub sends a message`.

### A job is acquired only for a free slot
**Chose:** an available job is acquired only while the dispatcher waits for an offer and no assigned job waits for its runner. A job acquired, or named by a `JobAssigned` message, gets a runner with its name on the row. A `JobAssigned` for a job that may already be in the count takes a runner the count wanted; while one of ours waits with no job, it starts none. A second assignment of a job that has a live runner adds nothing. `JobStarted` for one of our runner names tells the core it started, whatever job it names: GitHub gives any idle runner of the scale set any assigned job. `JobCompleted` tells it the job is over, with its `result`: only `succeeded`, `canceled`/`cancelled` and `failed` are read, any other word counts as unknown. A VM still running 30 s later is stopped. If its job had started, the result decides the ending: `succeeded` ends as a finished job, with a log line that the VM did not shut down by itself; cancelled ends as stopped; `failed` or unknown ends as runner lost: GitHub called the job failed and the VM had not ended by itself. A `JobCompleted` with no runner name means GitHub took the assignment back, so a runner kept for that job that has not started is stopped too. Jobs seen with no free slot are remembered, at most 100.
**Over:** booting runners without a free slot.
**Because:** nothing GitHub sends may raise the cap ([invariant 5](../../INVARIANTS.md)); the dispatcher's slots bound every offer. The capacity header sends the settings' cap, as advice to GitHub.
**Logs:** one line per batch (`github: 2 messages: JobAvailable 123, JobAssigned 123`), one per acquire and its result, one when a job waits and why (`github: job 123 waits: no VM slot`), and the session's statistics when it opens (`github: 1 job available at start, 0 assigned`).

### A job is known by its `jobId`
**Chose:** a message's job is its `jobId` (`JobMessageBase` in the client's `types.go` at f7a32d45), else its `runnerRequestId` if not 0. A message with neither is a job of its own: it matches no other job, so its `JobCompleted` with no runner name stops nothing.
**Over:** the `runnerRequestId` alone.
**Because:** GitHub sends `runnerRequestId` 0 in every message (measured 2026-12-20). All jobs were one job: a `JobAssigned` while another job ran was dropped as a repeat, and the count started a VM for it that read `Waiting for a job` until its runner started. A `JobCompleted` with no runner name stopped every runner not yet started.
**Not confirmed without a live call:** that GitHub sends `jobId`.

### A job's ref and run come from its messages
**Chose:** every job message carries `workflowRunId` and `jobWorkflowRef` (`JobMessageBase` in the client's `types.go` at f7a32d45). A ref that ends in `@refs/pull/<n>/merge` or `/head` gives `#<n>`. One in `@refs/heads/<branch>` or `@refs/tags/<tag>` gives the branch or tag. Any other gives no ref. The run id gives `Run <id>`. A field of the wrong type drops its fact, not the message. A runner the statistics started gets its facts with `JobStarted`.
**Over:** a REST call per job for the run or its pull request.
**Because:** Catflap does not poll GitHub for a job's details; its messages already carry the ref.
**Given up:** a job of a reusable workflow carries that workflow's own ref. `workflowRunId` is the run's id, as in its address, not the run's number in its workflow.
**Not confirmed without a live call:** that a pull request's job carries `refs/pull/<n>/merge`. GitHub documents that ref for `GITHUB_WORKFLOW_REF` on `pull_request`; `pull_request_target` runs on the base branch and shows it.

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

### A stop ends running jobs, then closes the session
**Chose:** Quit, and TERM or INT to the menu bar app, take one path; `serve` takes it on TERM, INT and HUP. The dispatcher asks for no more jobs and stops every VM. The scheduler waits up to 5 s for the VMs to end. Then it removes the runner of every job GitHub has not called over (call 12), so GitHub ends that job now, not when it misses the runner. Then it closes the session. The dispatcher gives the scheduler 10 s and the app quits after 15 s; what is left then is abandoned, with a log line. A VM that Stop Job or the time limit ends during its job loses its runner the same way.
The scale set is kept and found by name at the next start. A session left open blocks the next start, so the close may pass the once-a-minute floor.
**Over:** a signal's default action, and deleting the scale set, as the client's example does.
**Because:** TERM killed the app at once. The next start waited 80 s for the old session, and two jobs stayed in progress with no runner until someone cancelled them. Jobs queue while Catflap is off: it holds no runner and no VM. Decided in issue 57.
**Logs:** `github: stopping: waiting for 2 VMs to end`, `github: removed runner 7: its VM was stopped during its job`, `github: closed the session`. Past a limit: `github: stopping: 1 VM has not ended after 5.0 seconds; removing their runners`, `a scheduler did not finish stopping within 10.0 seconds; left it`, `quit: 15.0 seconds passed; what has not stopped ends with the app`.
**Not confirmed without a live call:** that GitHub removes a runner while it holds a job. GitHub's client names a `JobStillRunningException` for this call. If GitHub answers that way, the log reads `remove a runner: HTTP 400`, and the job ends when GitHub misses the runner.

### One personal access token, in the login keychain
**Chose:** one fine-grained token, entered with `catflap credential set github` from stdin, never argv, the environment or a file. Kept as a generic password in the login keychain under `com.delicatematter.catflap`. It goes only to call 1; a VM gets only its one-job config. Made for the organization, "Self-hosted runners: Read and write", no repository. GitHub's fine-grained permission list gives exactly this for call 1. A scale set is for an organization only: the settings take its name, and the address is built from it.
**Over:** a GitHub App: a client ID, an installation id, a private key and one more call. Not built.
**Measured:** in the App Sandbox, an ad hoc signed app adds, reads and deletes its own login keychain item with no prompt. The data protection keychain refuses it (`errSecMissingEntitlement`): it needs a keychain access group, which needs a provisioning profile. An ad hoc signature is the binary's hash, so each new build is a new app to the keychain, and macOS prompts once after an update. The app reads the token off the main thread ([menubar.md](menubar.md)).
**Not confirmed without a live call:** that call 2 and the Actions service accept a token with only these permissions.

### The runner gets its config only through its environment input
**Chose:** `catflap-with-docker`, the settings' standard command, decodes `CATFLAP_OFFER` into `ACTIONS_RUNNER_INPUT_JITCONFIG`, which the runner reads and clears. `dockerd` starts first, with neither variable in its environment. Then `run.sh` runs as `runner`. The VM powers off when the runner exits.
Without an offer that decodes, it exits 125 with a line naming `CATFLAP_OFFER`, never its value.
**Over:** `run.sh --jitconfig`, which puts the config in argv; and a second command, `catflap-github-runner`, for the decoding: the standard settings named the other one, so every runner started unconfigured, printed `Not configured`, and exited 0 with its job left assigned.
**Measured:** in a real VM with a stand-in config, no argv, no file under `/home/runner`, `/tmp` or `/var/log`, and no console line held the config. It stays in the runner process's environment block for the job's life. Without GitHub the runner gets as far as opening its session.
