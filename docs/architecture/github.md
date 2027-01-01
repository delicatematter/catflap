# GitHub scheduler

Code: `GitHubScheduler.swift`, `GitHubAPI.swift`, `Keychain.swift`, `setup/actions-runner.sh`. Tests run against a stand-in on loopback (`StandInGitHub.swift`); no test calls GitHub. The owner's steps: [docs/github.md](../github.md).

### Plain HTTPS calls, no client
**Chose:** the calls GitHub's own scale set client makes, written with `URLSession` in the core's process. No library, helper binary or new package.
**Over:** GitHub's Go client, or the `gh` tool.
**Because:** a client or a CLI is one more dependency to ship and trust.

### The calls
Checked against github.com/actions/scaleset at f7a32d45 (2026-12-16). `api` is `https://api.github.com`. `AS` is the Actions service address from call 2; every `AS` call adds `api-version=6.0-preview`. "Source only": in no GitHub documentation, only in that client's source.

| # | Call | For | Token | Written down |
|---|---|---|---|---|
| 1 | `POST api/orgs/{org}/actions/runners/registration-token` | A registration token | the owner's | REST docs; `client.go:907`, path `client.go:1078` |
| 2 | `POST api/actions/runner-registration`, `{url, runner_event: register}` | The AS address and an admin token. Retried on 401 and 403 | `RemoteAuth` registration token | source only, `client.go:1008` |
| 3 | `GET AS/_apis/runtime/runnerscalesets?runnerGroupId=G&name=N` | Find the scale set and its labels | admin | source only, `client.go:431` |
| 4 | `POST AS/_apis/runtime/runnerscalesets` | Create it: name, labels = name and guest labels, runner updates off | admin | source only, `client.go:585` |
| 5 | `POST AS/.../{id}/sessions`, `{ownerName}` | Open the message session: queue address and queue token | admin | source only, `session_client.go:44` |
| 6 | `GET queue[?lastMessageId=N]`, header `X-ScaleSetMaxCapacity` | Long poll: held about 50 s (GitHub's behavior), 202 when nothing came. The header is the jobs the set can hold now | queue | source only, `session_client.go:147` |
| 7 | `DELETE queue/{messageId}` | Acknowledge a handled message | queue | source only, `session_client.go:219` |
| 8 | `POST AS/.../{id}/acquirejobs`, `[runnerRequestId]` | Claim one job | queue | source only, `session_client.go:282` |
| 9 | `POST AS/.../{id}/generatejitconfig`, `{name, workFolder}` | A one-job config for a new runner name | admin | source only, `client.go:780` |
| 10 | `PATCH AS/.../{id}/sessions/{sessionId}` | A new queue token after a 401 | admin | source only, `session_client.go:81` |
| 11 | `DELETE AS/.../{id}/sessions/{sessionId}` | Close the session at shutdown | admin | source only, `session_client.go:74` |
| 12 | `DELETE AS/_apis/distributedtask/pools/0/agents/{runnerId}` | Remove a runner that took no job; the id is `runner.id` in call 9's answer | admin | source only, `client.go:881` |
| 13 | `DELETE AS/_apis/runtime/runnerscalesets/{id}` | Delete a scale set Catflap created whose labels or runner group are not the wanted ones, before call 4 | admin | source only, `client.go:657` |
| 14 | `GET AS/_apis/runtime/runnergroups/?groupName=X` | The id `G` of a runner group other than Default (id 1), before call 3 | admin | source only, `client.go:526` |

Not used: GitHub App tokens, and a PATCH of a scale set's labels: measured, it answers 200 and changes nothing.

### Most of it is public preview
**Chose:** calls 2 to 11 although only call 1 is documented. The client's README says "Public Preview".
**Over:** the documented REST call for a one-job config, which gives no signal that a job waits without polling.
**Because:** Catflap does not poll GitHub every few seconds for job updates. GitHub's ARC uses this client as its only API client.
**Given up:** if GitHub changes a path, a field or the version string, the scheduler logs the failing step with its HTTP status and retries with backoff. No job runs until the code follows. The VM, relay and check do not use these calls.

### Runners follow GitHub's count
**Chose:** a job a `JobAssigned` message names gets a runner, with its name on the row. A counted runner starts for each job GitHub's latest statistics hold for the set that no runner here has started or waits for: `totalAssignedJobs` less the larger of `totalRunningJobs` and our runners on a job. Counted runners start within the slots, after any available job, once the session's first poll has answered. An available job whose acquire fails waits for the next poll; a counted runner does not wait with it. A named job takes a counted runner not yet on a job, so it gets no second one. A runner that ends without a job has its registration removed (call 12). If it failed, ended by itself or reached the start limit, the next one waits 5 s, doubling to 2 minutes, until a runner made since the last wait began starts a job. A timer starts it when the wait ends, since the next poll answer can be 50 s away. One Catflap or the owner stopped, as a pause does to an offer, adds no wait: that says nothing about the next runner.
**Over:** a VM only for a job a message names, so a job GitHub stops naming never runs here.
**Because:** measured on 2026-12-21. After a job's third assignment GitHub names it no more, but keeps it assigned to the set and in `totalAssignedJobs`. An idle runner of the set takes such a job within 1 s. A session opened more than 300 s after an assignment first gets the assignment and its take-back, with a dead id. GitHub's own controller runs runners for `totalAssignedJobs` and never reads `JobAssigned` (actions-runner-controller at 98a91128, `cmd/ghalistener/scaler/scaler.go`). A runner made before the wait began says nothing about whether the next VM can start: the one working macOS runner of a set kept starting jobs while every other start failed, and each start reset the wait to 5 s. So one that got none by the start limit most likely never got online, and trying again is right; holding back until the count changed could leave its job waiting forever.
**Still:** no VM is kept warm ([scheduler.md](scheduler.md)). A counted runner is for a job GitHub counts as assigned to this set.
**Given up:** a job GitHub counts but hands to nobody keeps one idle runner booting, with at most 2 minutes between. A job can be taken back or cancelled before its runner registers; that VM keeps its row's name until it starts a job or reaches the start limit. A job whose runner Catflap stopped counts as running, so it starts nothing. A counted runner the owner stops starts again at once while GitHub still counts its job. A short job whose start and end share a batch with lagging statistics can start one counted runner that idles to the start limit; counting such jobs was rejected because it can leave a job GitHub only counts without a runner.
**Not confirmed:** why GitHub sometimes sends no new `JobAssigned` after a session's first batch. The statistics and the header are logged to find out.
**Logs:** `github: statistics at start: 0 available, 2 assigned, 0 running, 0 runners, 0 idle`, a line like it each time a count changes, and `github: a job assigned to the set has no runner here; starting a counted runner`.

### A job is acquired only for a free slot
**Chose:** an available job is acquired only while the dispatcher waits for an offer and no assigned job waits for its runner. A job acquired, or named by a `JobAssigned` message, gets a runner with its name on the row. A second assignment of a job that has a live runner adds nothing. `JobStarted` for one of our runner names tells the core it started, whatever job it names: GitHub gives any idle runner of the scale set any assigned job. `JobCompleted` tells it the job is over, with its `result`: only `succeeded`, `canceled`/`cancelled` and `failed` are read, any other word counts as unknown. A VM that ended by itself ends with that result ([scheduler.md](scheduler.md#a-job-ends-as-its-scheduler-says)). A VM still running 30 s later is stopped. If its job had started, the result decides the ending: `succeeded` ends as a finished job, with a log line that the VM did not shut down by itself; cancelled ends as stopped; `failed` or unknown ends as runner lost: GitHub called the job failed and the VM had not ended by itself. A `JobCompleted` with no runner name, or `""` as GitHub sends it, means GitHub took the assignment back. A runner kept for that job that has not started is freed, not stopped: it takes the next assignment waiting here, or any job GitHub gives it, and ends at the start limit if none comes. Stopping it killed it whenever GitHub gave it another job during the 30 s grace, and GitHub does that within 1 s ([above](#runners-follow-githubs-count)). That job then hung about 10 minutes. Messages are read in list order. Jobs seen with no runner here are remembered, at most 100 of each kind, available and assigned.
**Over:** booting runners without a free slot.
**Because:** nothing GitHub sends may raise the cap ([invariant 5](../../INVARIANTS.md)); the dispatcher's slots bound every offer.
**Logs:** one line per batch, and one more for all its messages that could not be read. The batch line names its first 20 messages and counts the rest, with the first 8 characters of each `jobId` and each `JobCompleted`'s result (`github: 2 messages: JobAssigned 3f2a9c1b, JobCompleted 3f2a9c1b canceled, no runner`). Then one line per acquire and its result, and one when a job waits and why (`github: job 123 waits: no VM slot`, `paused` while the Mac is paused, or `low on disk` while its kind is held for room).

### The runner's exit code says nothing of its job
**Chose:** a job's ending comes from `JobCompleted`.
**Over:** `ACTIONS_RUNNER_RETURN_JOB_RESULT_FOR_HOSTED`, which makes the runner exit with the job's result: it is for GitHub's own runners, and `run.sh` turns most codes into 0 anyway.
**Because:** in actions/runner at 55f52e57, `Runner.cs` returns success after a one-job run whatever the job's result.

### Each guest accepts the labels Settings give it
**Chose:** a scale set's labels are its own name, then its guest's labels from Settings, each once, case aside. They are per guest, not per entry; an empty list means the name only. The defaults are `catflap-linux`, `catflap-macos` and `catflap-macos-gpu`, so a file without labels reads as before.
**The name** is this Mac's own. In the app, with no entry yet, it starts as the Mac's computer name, made valid and cut so `<name>-macos-gpu` stays within 64 characters. Two Macs then start with different names. Only the app reads the computer name: tests get `catflap`, and `catflap serve` takes the name from its file.
**A found set** whose labels differ, case aside, is deleted (call 13) and created again before its session opens, but only if this Mac created it. Any other is left alone, and the entry reads `scale set name <name> in use`. The ids it created are kept by organization and name in `Application Support/Catflap/scale-sets.json`, not in the settings: those are the owner's, and this is derived. A set found with the wanted labels counts as created, so an install from before the file keeps its set. One listed with no labels is kept and not counted. A delete answered 404 counts as done. Another program's scale set, like an ARC server's, must not have a Mac's set name: Catflap finds its set by name, so it would recreate that set or fight over its session. Share through a label only.
**Over:** a fixed shared label per guest. Deleting any set of the name, which can delete another fleet's or another Mac's set. Never deleting, and refusing any set whose labels differ: the owner changes `Accepts` in Settings, and would then have to delete the set on GitHub by hand each time. Whether GitHub's scale set object carries a mark of who created it: not checked.
**Because:** a job goes to a set whose labels hold all its `runs-on` labels. Accepting a label that workflows already use takes their jobs with no change to them. Labels change only on create.
**A label** is 1 to 255 bytes as ARC's chart checks (actions-runner-controller at 98a91128, `charts/gha-runner-scale-set/templates/autoscalingrunnerset.yaml`), with no space, since Settings split on it, and no control or format character, like a zero-width space or a bidi mark, since a reader cannot see one. ARC sets no count, character set or reserved word.
**Measured** on 2026-12-21, at repository level: the name is a label only if the create lists it. With two sets sharing a label, each job goes to one session as `JobAssigned`, with no `JobAvailable`. A session gets at most its capacity header's count of jobs (headers of 1 and 0 got 1 job and none); the rest stay queued. A job assigned to a set with no runner is assigned again after 300 s, maybe to the same set. A label equal to another set's name shares its jobs, with no priority.
**Given up:** another Mac or an admin using the same name and labels can have its set adopted, and later deleted. An install from before the file whose labels changed in the same update must delete its old set by hand.
**Not measured:** what happens to jobs queued for a set when it is deleted.
**Logs:** `github: the scale set my-mac has other labels; deleting it`, `github: created the scale set my-mac with my-mac, catflap-linux`, `github: the scale set my-mac has other labels and Catflap did not create it; delete it on GitHub or pick another name; trying again in 5.0 seconds`.

### An entry's scale sets live in the runner group it names
**Chose:** an optional `group` on each GitHub entry, Default when left out. `default` in any case is Default too, id 1, with no call. Any other name is looked up (call 14), and only a group of exactly that name is used; anything else fails the start and never falls back to another group. A name is unique only within a group (github.com/actions/scaleset at f7a32d45, `client.go:584`), so the set this Mac created in its old group is deleted (call 13) when the group changes. Two entries with the same organization and name are refused: in different groups they would delete each other's sets, since the memory knows a set by organization and name.
**Over:** a group per guest: the public-repository need is the organization's. The group's id in the settings, which the owner cannot see on GitHub. Falling back to Default, which would quietly take no jobs from a public repository.
**Because:** a runner group lets in only private repositories by default, Default included (GitHub's page "Managing access to self-hosted runners using groups"). A public repository reaches a self-hosted runner only through a group set to allow it. That group holds only the Mac's sets, since each job runs in a VM that is thrown away; the server's runners stay in Default. The owner's steps: [docs/github.md](../github.md).
**Not measured:** call 14 against GitHub, and whether its name match ignores case. An answer naming a group of another case reads as `no runner group`.
**Logs:** `github: no runner group Public on GitHub; create it or change Group in Settings; trying again in 5.0 seconds`, `github: deleted the scale set my-mac Catflap created in another runner group`.

### The capacity header is what the set can hold now
**Chose:** each poll sends `X-ScaleSetMaxCapacity` as the larger of GitHub's `totalAssignedJobs` and the set's jobs not over (with a runner or waiting for one) plus the free slots of its guest. Linux sets share the settings' most VMs, the two macOS sets share the macOS limit. A paused or stopping Mac reads no free slot, and so does a kind of job held for room on the disk ([limits.md](limits.md)). The header is logged when it changes: `github: capacity header 3`.
**Over:** the settings' cap, or the macOS limit, sent as is; and the set's jobs plus free slots alone.
**Because:** GitHub gives a set a new job only while the header is above the jobs it counts as assigned to the set (measured 2026-12-21: at 0 nothing came for 3.5 minutes, at 2 both jobs came within 1 s). Jobs it holds with no runner here count there, so a header without them blocked every new job. The larger, not the sum: the free slots go to those jobs first. A fixed cap counted slots that another set, a VM in its grace or a pause held, so GitHub could give this Mac a job that waits while another Mac sits idle.
**Given up:** the header is read when a poll starts, so a slot freed during the 50 s hold reaches GitHub with the next poll. Two organizations' entries each count the same free slots. The `<name>-macos` and `<name>-macos-gpu` sets each report the whole macOS free count, so with one slot free both can get a job; one then sits assigned with no runner for 5 minutes. A job whose runner Catflap stopped holds a place in the header until GitHub ends it.

### A job is known by its `jobId`
**Chose:** a message's job is its `jobId` (`JobMessageBase` in the client's `types.go` at f7a32d45), else its `runnerRequestId` if not 0. A message with neither is a job of its own: it matches no other job, so its `JobCompleted` with no runner name frees nothing.
**Over:** the `runnerRequestId` alone.
**Because:** GitHub sends `runnerRequestId` 0 in every message (measured 2026-12-20). All jobs were one job: a `JobAssigned` while another job ran was dropped as a repeat, and a `JobCompleted` with no runner name stopped every runner not yet started.
**Measured** on 2026-12-21: every message has a GUID `jobId`. It names an assignment, not a job: each re-assignment has a new one.

### A job's ref comes from its messages
**Chose:** every job message carries `jobWorkflowRef` (`JobMessageBase` in the client's `types.go` at f7a32d45). A ref that ends in `@refs/pull/<n>/merge` or `/head` gives `#<n>`. One in `@refs/heads/<branch>` or `@refs/tags/<tag>` gives the branch or tag. Any other gives no ref. A field of the wrong type drops its fact, not the message. A runner that starts another job than its own takes that job's facts with `JobStarted`.
**Over:** a REST call per job for its pull request.
**Because:** Catflap does not poll GitHub for a job's details; its messages already carry the ref.
**Given up:** a job of a reusable workflow carries that workflow's own ref.
**Not confirmed without a live call:** that a pull request's job carries `refs/pull/<n>/merge`. GitHub documents that ref for `GITHUB_WORKFLOW_REF` on `pull_request`; `pull_request_target` runs on the base branch and shows it.

### GitHub is not trusted
**Chose:** every answer is cut off at 1 MiB before it is parsed; the largest known one is 50 job messages. Each call has a deadline. Redirects are refused; only HTTPS is called. Strings from GitHub are data: labels are cleaned, the session id must be a UUID, the config must be base64 of at most 64 KB. An unknown message type is acknowledged and ignored; a malformed one is logged without its body. Log lines name the step and status, never a URL, token or body.

### Tokens go only to listed hosts
**Chose:** the admin and queue tokens go only to a host ending in `.actions.githubusercontent.com`, on HTTPS port 443, with no user info. The service and queue addresses are checked when an answer names them, and every request is checked again before it is sent. A refused address ends that step with a log line naming the cleaned host. The owner's token goes only to `api.github.com`. Tests inject an allow list for the stand-in.
**Over:** any HTTPS host an answer names, which let a hostile answer send a token to `169.254.169.254` or any other host.
**Because:** this is the narrowest list the evidence supports. GitHub's self-hosted runner page lists `*.actions.githubusercontent.com` as the one Actions service host. The runner's source (`ConfigurationStore.cs`) treats that suffix as the hosted service, and its tests and network checks name `pipelines.`, `broker.` and `vstoken.` under it. The scale set client names no service host: its tests use `actions.example`. Found in review.
**Revisit if:** a real run logs "refused the host" for a GitHub host.

### A session conflict waits
**Chose:** a 409 on opening the session waits 5 s, doubling to 2 minutes. A dropped poll or an unreadable message waits 1 s, doubling to 1 minute, on the same session. Any other failure closes the session and opens a new one after the backoff. A 404 also drops the scale set's id, so the next try finds or creates the set: its owner or another Mac may have deleted it. Only a poll that answers 200 or 202 with a readable body resets a backoff. Polls are at least 1 s apart, whatever GitHub answers. The owner's token is used at most once a minute, whatever the admin token's expiry says. Closing a session may use it once more, inside that minute.
**Over:** deleting the scale set to clear a stale session.
**Because:** what GitHub does with the session a crash left open is not known; the client has no code for it. A backoff reset on each new session kept a failing poll at 36 tries a minute; found in review.
**Revisit if:** a real crash shows the old session blocks a new one for long.

### A stop ends running jobs, then closes the session
**Chose:** Quit, and TERM or INT to the menu bar app, take one path; `serve` takes it on TERM, INT and HUP. The dispatcher asks for no more jobs and stops every VM. The scheduler waits up to 5 s for the VMs to end. Then it removes the runner of every job GitHub has not called over (call 12), so GitHub ends that job now, not when it misses the runner. Then it closes the session. The dispatcher gives the scheduler 10 s and the app quits after 15 s; what is left then is abandoned, with a log line. A VM that Stop Job or the time limit ends during its job loses its runner the same way.
The scale set is kept and found by name at the next start, unless its labels changed. A session left open blocks the next start, so the close may pass the once-a-minute floor.
**Over:** a signal's default action, and deleting the scale set, as the client's example does.
**Because:** TERM killed the app at once. The next start waited 80 s for the old session, and two jobs stayed in progress with no runner until someone cancelled them. Jobs queue while Catflap is off: it holds no runner and no VM.
**Logs:** `github: stopping: waiting for 2 VMs to end`, `github: removed runner 7: its VM was stopped during its job`, `github: closed the session`. Past a limit: `github: stopping: 1 VM has not ended after 5.0 seconds; removing their runners`, `a scheduler did not finish stopping within 10.0 seconds; left it`, `quit: 15.0 seconds passed; what has not stopped ends with the app`.
**Measured:** GitHub answers `remove a runner: HTTP 400` while the runner holds a job, and the job stays in progress about 10 minutes, until GitHub misses the runner. The next entry ends it at once.

### A stopped job's runner ends the job itself
**Chose:** before a job VM is stopped by Quit, TERM or Stop Job, the VM host marks the last block of its config disk. The guest init checks that block each second. When the mark appears, the init sends TERM to the job's process. `catflap-with-docker` runs the runner with `setpriv`, which keeps that pid, and sets `RUNNER_MANUALLY_TRAP_SIG=1`. With that set, `run.sh` passes the signal to the runner. The runner cancels its job and reports it to GitHub. The job's annotation reads "The runner has received a shutdown signal". Catflap waits up to 10 s for the VM to end, then stops it. The time limit still stops a VM at once.
**Over:** any GitHub call. GitHub's client has none that ends another runner's job; its `RemoveRunner` is the call that answers 400. The REST call `force-cancel` for a run needs Actions write on each repository, which the token does not have.
**Because:** in actions/runner at 55f52e57, SIGINT or SIGTERM makes `Runner.Listener` call `ShutdownRunner(UserCancelled)` (`Runner.cs`). The job's steps get SIGINT, then SIGTERM 7.5 s later (`ProcessInvoker.cs`). The job then completes with an error (`JobRunner.cs`). `run.sh` passes TERM on only with `RUNNER_MANUALLY_TRAP_SIG`, which GitHub's ARC runner pods set too. `runuser`, which ran the runner before, sends SIGKILL 2 s after it passes a signal on.
**Measured:** in a real VM on the Actions runner image, a stand-in job trapped TERM. It ran as `runner` with the `docker` group and `HOME=/home/runner`. On a stop it got TERM and ended itself 2 s later. The VM stopped by itself 3 s after the stop. Not measured with a live GitHub job, which needs the owner's token.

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
