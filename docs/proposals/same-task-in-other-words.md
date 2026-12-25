# Proposal: reuse saved steps when the same task is said in other words

Status: **proposal, not built.** Siim decides whether to build it.

## What Superdive does today

When the Brain plans a task and it finishes cleanly, Superdive keeps its steps (`recipes.json`). Next time, it reuses
them only if the request has **the same words** (after small fillers such as "please" are dropped) **in the same app**.

What happened in real use, 18–23 December 2026:

- 128 tasks were logged and 111 of them were planned by the Brain.
- 19 tasks were kept and **0 were reused**. No request was ever said with the same words again.
- 15 of the 19 kept tasks were one step long, so reusing them saves at most one Brain wait.

This proposal: let Jev decide that a new request is the same task as a kept one, so "open my invoices folder" can reuse
what worked for "show the invoices folder".

## What it would have saved on the 128 logged tasks

| | Tasks | Brain time |
|---|---|---|
| All Brain-planned tasks | 111 | 1,012 s |
| Done in one clean pass (the only kind that can be kept or stood in for) | 65 | 240 s (median 3.1 s) |
| …with two or more steps | 11 | 76 s (median 6.2 s) |

- **Same words** (today): 0 reuses, 0 s saved.
- **Same task in other words**: only two pairs of kept requests share even half their words, and each pair is in two
  different apps. Reuse stays within one app, so **0 reuses, 0 s saved**.
- **Ceiling:** if every clean task had been a repeat, about 240 s (a quarter of the Brain's time). Nothing in these
  five days comes close.

What it costs: one Jev check for each Brain-bound request that has kept steps in the same app. A comparable Jev
classification (`route`) took a median of 168 ms (p90 293 ms). Run alongside the Brain's first turn, it adds no wait,
only Jev tokens.

## When it must not reuse steps

Each of these rules is checked in code before Jev is asked. If any one holds, the Brain plans as today.

1. **Another app, or another site.** The front app must be the one the steps were kept in. In a browser the site
   must match too (the web area's host). If the host can't be read, only same-words reuse applies.
2. **Different content words.** Names, numbers, dates, times, amounts, email addresses, file names and quoted words
   must be the same in both requests. "Message Anna" and "message Mart" are different tasks, even though they're
   worded alike.
3. **Opposite meaning.** No reuse when the two requests differ in a direction word: on/off, open/close, show/hide,
   start/stop, mute/unmute, next/previous, up/down, more/less, add/remove (in Estonian too: sisse/välja,
   ava/sulge, järgmine/eelmine).
4. **Typed text.** A kept step that types something is reused only if that text appears in the new request. Typed text
   is the most likely to be wrong in a new context.
5. **One-step tasks.** Matching by meaning applies only to kept tasks of two or more steps. A one-step task saves
   about 3 s, and a wrong guess costs more.
6. **Already excluded from keeping, unchanged:** questions and tasks that end with an answer, sensitive apps, any
   send, delete or purchase, tasks that were corrected, stopped, declined or re-planned, and Brain-written text.
7. **Jev is unsure.** Reuse only when Jev puts "same task" at 0.9 or higher. Anything lower goes to the Brain.

## How a wrong match is noticed and stopped

- **Before any step:** the rules above, then Jev's confidence.
- **At each step:** each reused step still finds its target on the screen as it is now. If the first step's target
  isn't there, nothing has been done yet: the reuse is dropped and the Brain plans.
- **After the last step:** Superdive checks the screen against the new request, not the old one ("does the screen
  show that *open my invoices folder* is done?"). If not, the Brain takes over from where things are, as it does
  today when a reused step fails.
- **By the user:** Superdive shows that it's reusing earlier steps, as it does today. If the user says stop or no, or
  asks again within two minutes, Superdive notes that these two requests aren't the same task and never pairs them
  again. The kept steps stay for their own wording.
- **In the log:** a new `fast_path` value, `recipe_meaning`, plus Jev's confidence as a number, so wrong matches and
  time saved can be counted. No words are logged.

## Recommended order, if it goes ahead

1. **Shadow mode first, for a week.** For each Brain-bound request, Jev decides whether it would reuse steps, but
   nothing is reused. The log records whether the Brain then planned the same steps (same step kinds and targets).
   That gives the real rate of agreement and the time that would have been saved, without risk.
2. **Turn it on only if** the agreement is at least 95% and the time saved is worth it.

On the use so far the answer would be "not worth it": nothing repeated. The more useful question for Siim may be
whether to keep reusing steps at all (on by default today), or to turn it off until there are repeated multi-step
tasks.

## Decision for Siim

1. **Leave it as is** (same words only). It costs nothing and does no harm. (Recommended.)
2. **Build shadow mode** to measure, then decide on real numbers.
3. **Turn step reuse off by default.**
