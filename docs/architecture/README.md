# Architecture notes

Written by agents, for agents, to guide the next change. They are guidance, not a spec; [`INVARIANTS.md`](../../INVARIANTS.md) is what binds.

## Belongs here

- A decision and its trade-off: what we chose, what we gave up, why.
- A constraint the code cannot show: a platform quirk, a measurement, a hard rule.

## Does not

- What the code does, or how. Read the code.
- History. Git has it.

A note about something not built is marked **planned** at the top, and every entry in it is a plan. Delete the mark when the code lands, and check each entry against the code then.

## Shape

One file per area, created when the area has its first real decision. Each entry:

```markdown
### <the decision, in a few words>
**Chose:** …
**Over:** …
**Because:** …
**Revisit if:** …
```

**Because** gives the reason in the project's own words, never as a quote of a person. An open decision says so and names its issue.

A file longer than about a page is too long: cut or split it. When a decision changes, rewrite or delete its entry in the same pull request.

- [ci.md](ci.md): what CI runs, and where.
- [guests.md](guests.md): the life of each guest, and how they compare.
- [macos.md](macos.md): the macOS base.
