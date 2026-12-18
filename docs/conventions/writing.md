# Writing

Write so a person gets it on the first read. This goes for docs, issues, pull requests, commit messages, code comments and error messages.

File names and text are American English: behavior, color, catalog.

## The rules

1. **Say the one thing that matters. Cut the rest.** Edge cases and how it works inside go in the architecture notes, not in a message or a comment's first line.
2. **Use the simple word.** See the table below.
3. **Write short sentences in the order you would say them.** Subject, verb, object. One idea per sentence. No clause inside a clause. No stacks of nouns. Say "if empty" or "when off", not "Unset:". No comparison the reader has to resolve: say what happens.
4. **Talk to the reader.** "How long to wait…", "Run this".
5. **Use the word the reader sees.** Use a term from [`vocabulary.md`](../architecture/vocabulary.md) in docs. In a message to a person who has not read it, use the everyday word.
6. **Keep it short and true.** If the short version would say something false, find another short one. Never give up truth to be short. Never give up short to be complete.
7. **Read it aloud.** Would you say it to a friend? If not, rewrite it.
8. **Say planned things as planned.** A doc never says more than the code does. A concept not built is marked planned.

Short means fewer ideas, not fewer words for the same ideas. Dropping "the", "a" and verbs makes text harder to read, not shorter.

Keep a precise technical term when a simple word would lose what it means, like "entitlement" or "initrd".

## Before and after

| Before | After |
|---|---|
| The relay declines to establish an outbound connection whose destination is not an address on the public internet. | The relay refuses any address that is not on the public internet. |
| A VM is subsequently destroyed in the event that its time limit is reached. | The VM is destroyed when its time limit passes. |

## Use the simple word

| Instead of | Say |
|---|---|
| request | ask |
| therefore | so |
| receive | get |
| obtain | get |
| utilize | use |
| in order to | to |
| prior to | before |
| subsequently | then |
| additionally | also |
| however | but |
| approximately | about |
| sufficient | enough |
| attempt | try |
| commence | start |
| terminate | stop |
| permit | let |
| require | need |
| indicate | show |
| determine | find or decide |
| modify | change |
| assist | help |
| numerous | many |
| provide | give |
| retain | keep |
| select | pick |
| display | show |
| initiate | start |
| perform | do |
| ensure | make sure |
| via | through |
| in the event that | if |
| is able to | can |
| the majority of | most |
| with regard to | about |
| whether | if |
| e.g. | like |
| besides | also |
| verify | check |
