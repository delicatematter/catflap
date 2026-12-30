# Catflap

A macOS menu bar app that runs each job in a fresh Linux or macOS VM on the Mac it runs on. Jobs come from schedulers; GitHub Actions is the first. The job shares the Mac's CPU and memory and nothing else.

- Design and architecture notes: [`docs/architecture/`](docs/architecture/README.md)
- What always holds: [`INVARIANTS.md`](INVARIANTS.md)

## Approach

- **[`INVARIANTS.md`](INVARIANTS.md) is what always holds.** Only the maintainer changes it. Read it before designing; a pull request that breaks one is wrong.
- **Write so a person gets it on the first read.** Read [`docs/conventions/writing.md`](docs/conventions/writing.md) before you write anything a person reads: docs, issues, pull requests, commits, errors.
- **Write down the trade-off and the why.** Every decision that shapes the code gets its reason recorded. What and how are evident from the code; leave them out.
- **Architecture notes stay very lean.** They guide future changes. They never restate the code. Rules for them: [`docs/architecture/README.md`](docs/architecture/README.md).
- **A decision and its note move together.** The pull request that makes or reverses a decision updates the note.
- **Nothing private in public.** Code, tests, docs, commits, pull requests and issues hold no person's name or email, no secret, nothing about anyone's machine or network, and no quote from a conversation. Turn the checks on in your clone: `git config core.hooksPath .githooks`.
- **One vocabulary.** [`docs/architecture/vocabulary.md`](docs/architecture/vocabulary.md) names every concept once. Reuse its terms; a new concept gets an entry in the same pull request, never a second name.

## Host safety

Catflap's builds, tests and VMs are heavy, and they share the machine they run on.

- Bound every build, test run, container and VM in time, and watch memory and disk while they run.
- Delete what you made when you end, also on failure: build folders, temp files, containers, VMs and worktrees.
- A test leaves no file behind in the temp folder.
- Stop or delete only what you started. Never reboot a machine you do not own.
