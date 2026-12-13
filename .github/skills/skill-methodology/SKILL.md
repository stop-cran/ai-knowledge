---
name: skill-methodology
description: Use as the author or coordinator to write an agent skill, revise one from run feedback, or organize its regression review. Not for an agent that only runs the target skill or reviews it on request.
---

# Write and maintain an agent skill

Produce a skill that another agent can use on a real task without the author's
session. The handoff should say what worked, what remains unverified, and where
the next run can find the owner's decisions. Put instructions for the runner in
the **target skill**; the runner should not need this methodology.

## Boundaries

- Get explicit, recorded consent before spending money, using an external
  service, or overwriting user files. Existing files, credentials, or a
  successful earlier run are not consent.
- The owner decides changes to the maintained skill and its code. Distinguish
  a proposal, an approved change, and a change that has actually been made.
- Check the result itself. A successful exit or an output file is not proof of
  quality; a refusal is only correct if it refused for the expected reason.
  Distinguish observations from explanations you have not tested.

## Choose a route

| Starting point | What to do |
|---|---|
| New skill | Define the result and boundaries. Build the repeatable checks, write the shortest usable route, run each documented command and example, then use the skill for a real task and inspect its output. |
| Feedback from a run | Classify the discrepancy before changing anything. Record the owner's decision in the receiving project as described below. |
| Substantive batch of edits | For changes to supported behavior, routes, safeguards, contracts, or quality claims, check the changed behavior yourself, then arrange independent regression review on a fixed revision or snapshot. |

These are defaults, not lists of the only permitted actions. If the route does
not fit, stay within the boundaries and report what you did differently and why.

## What the runner needs

Start the target skill with the goal, the expected deliverable, the boundaries
and the default route, in that order. Say explicitly that the route is a
default: a missing instruction is not a prohibition, and when the route does
not fit, the runner may deviate within the boundaries and must report what it
did differently and why. Put runnable commands next; leave detailed contracts,
maintenance notes and past cases for reference.

- **Enforce mechanical invariants where the action happens.** Use code and
  tests for constraints such as rejecting an overwrite or checking an export
  before publication. Describe only what is enforced, including on failure
  paths; if a check covers a particular list, don't promise an entire class.
  Leave decisions about meaning or quality to the person or agent judging the
  result. A procedure that needs no executable helper need not invent one.
- **Test a model against what it models.** When a tool reimplements another
  system's behavior (a simulator of an app's scheduling, an exporter that
  mirrors its queries), check each reimplemented rule against that system's
  own code, for example with golden cases run through it. A careful reading
  of the source is not that evidence. List the modelled rules with their
  tests, so a runner can see which parts are unchecked.
- **Explain how to handle failures.** Use the distinctions in the table below.
  For a correct refusal, change the input or seek the required permission,
  not a weaker check. If the cause is unknown, record the observation as such.
- **Specify the run report.** Separate verified results from hypotheses. List
  any deviations from the default route with their reasons. For each
  discrepancy give *observed → expected → proposed change*, with an anchor such
  as a file, failing example, or output row. Check reported counts, paths and
  examples against the artifacts. The coordinator prioritizes proposals; a
  one-off inconvenience is not by itself a reason to add a rule.
- **Name the feedback destination.** Tell the runner where to leave the
  report, who decides on proposals, and where that decision can be found on a
  later run, for example by pointing to the project instructions or README
  that name the decision log. A private conversation or temporary session file
  is not enough.

## Turn a lesson into a decision

| What the evidence shows | Appropriate response |
|---|---|
| An existing instruction was not followed | Correct the result and how compliance is checked; don't restate the rule. |
| A tool is defective, or its behavior differs from the stated contract | Establish the intended behavior. Fix the tool and add a regression test, or correct a promise the tool was never meant to make. |
| The instruction was followed, but the result missed the goal | Revise the requirement. |
| No instruction covers a likely recurring error | Add the smallest rule or route that closes the gap. |
| A rule is unused or obstructs good work | Propose removing it. |
| A transient environment failure or a fact about just one input | Record a project or run note; don't generalize it into the skill. |
| A dependency changed | Confirm the changed behavior, agree on the supported contract with the owner, and exercise the updated procedure. |

Match the response to the risk and the recurrence. A first observation may
need only a note. If the error recurs despite guidance, use an explicit rule
or a tested mechanical check. If that still fails, change the order of work.
Do not wait for a repeat to enforce a boundary. Before adding a rule, ask what
it inadvertently permits, where its single maintained definition belongs, and
whether the same defect exists in other outputs or copies.

**Keep the decision in the receiving project, not in the installed skill.**
Use an existing project log or tracker accessible to the next run. If none
exists, agree on a durable project-relative location with the owner (for
example, `skill-lessons.md` at the project root). Record that location in the
project's instructions or README, not inside an installed skill folder: an
update or reinstall of the skill can replace that folder. If you cannot write
there, hand the entry to the owner and say it was **not saved**.

One entry needs: skill name; observed, expected and proposed change; evidence
anchor; owner's decision (including rejection or deferral) and reason;
outcome, recorded separately from the decision: either applied, with where
that can be confirmed (commit, file or test), or not applied, with its state
(pending, deferred or rejected) and the reason; and later effect
(`later_effect`). At the next edit or review of that skill, the coordinator
records whether the case recurred, with evidence, or marks it unknown. Use the
same process, with `skill-methodology` as the skill name, for feedback about
this methodology; its log location also belongs in the project's instructions
or README.

*Example entry (illustrative):* `csv-export` wrote a file but left out the
last input row. Expected all rows; the two-row fixture produced only its
header and first row. Proposed: fix the writer and compare parsed rows in a
regression test. Owner: accepted; the contract already requires every row,
so no new prose rule. Outcome: applied; the writer fix and its regression
test are in the same commit. Later effect: unknown until a subsequent run
checks it.

## Review after edits

1. **Check the change before handoff, and record each check below and its
   result in the handoff,** including any check you could not perform and why.
   Exercise the original case and relevant edges (empty or mixed input, just
   below and above a limit). A regression test must reach the behavior and
   fail for the original reason before the fix, then pass after it. An import
   or collection error is not that evidence. If the old interface cannot run
   the new suite, use a compatible end-to-end example and state the
   limitation. Compare the old and new route: name any steps removed. Identify
   the available command or tool for each new action and a named test for each
   claimed guarantee; otherwise qualify the claim. When code changes, find
   every promise in the skill text about the changed behavior and recheck it
   against the new code.
   If the feedback path changed, leave a trial entry in an authorized test
   location and verify a fresh reader can retrieve it via the documented route.
2. **For substantive changes, arrange two fresh, independent, read-only
   reviews.** This applies when a skill or tool change alters supported
   behavior, routes, safeguards, contracts, or quality claims. Give both the
   same snapshot and broad task; neither sees the other's findings before
   reporting. Optional angles (for example, code versus its promises, or
   instructions as a runner would read them) must not replace the shared task.
   If there is a finished output to judge, add a third review comparing it with
   its source. For wording-only changes or narrow corrections that leave those
   areas unchanged, the author's direct review may replace the two-review
   default; state why in the handoff. This does not waive checks for changed
   promises or resolution of any finding that could meet the Blocker/Major bar.
   Reviewers need the target and its contract, not this authoring skill.
   Read-only means the author's files, branches and remote stay unchanged. A
   reviewer may check that a test fails without its fix in a disposable copy
   of the snapshot, and reports doing so.
3. **Verify the reports.** For each finding, check its anchor and record
   confirmed, partly confirmed, mistaken, or still unverified, with the reason.
   Check positive claims too: identify the test that actually exercises the
   promised behavior. Two reviewers agreeing raises priority, not certainty.
   Tell the owner what changed, what evidence supports it and what remains open.
   Before closing the round, record `later_effect` for the earlier entries
   about the same skill.
4. **Decide when to stop.** Rate a finding Blocker or Major only if it can
   prevent producing the required deliverable for a supported case, change
   its conclusion, break a boundary (privacy, consent, overwrite) or make a
   promised guarantee false; everything else is Minor.
   When reviewers rate the same finding differently, decide by this
   definition and record why. Fix Blockers and Majors, then have the next
   round review only the changes since the reviewed snapshot and what they
   touch. Fix the Minors you take in the same batch rather than opening a
   round for them, and log the ones you defer. Stop when no confirmed Blocker
   or Major remains open and their fixes have been re-reviewed. Resolve any
   still-unverified finding that could meet that bar before stopping; a
   finding verified as mistaken does not require another round.

## When a comparison is worth running

Consider an A/B when the procedure's value is unclear or after a major rewrite;
it is not part of installation or a substitute for running an ordinary example.
Compare the same real task in separate sessions, with and without the skill.
If the skill is for authors, vary what the authors receive, then have fresh
runners use both resulting skills on the same cases.
Freeze the conditions, cases and criteria before either run. Have a blind judge
assess the outputs without knowing assignments or costs. Record actual model
routes and resource use when available, separately from the verdict; identical
requested settings need not mean equal resources.

Report additional probes on both variants separately from the predefined
cases. Improve a chosen result outside the frozen snapshots: reproduce, fix,
rerun and review. A later fix does not change the original verdict.

This guidance grew from real runs and small comparisons. One authoring
comparison tested an earlier draft of this guidance, not this edition. Its
predefined cases did not distinguish the two implementations; an additional
probe found a false clean result only in the control. There was one task, one
author per condition, one judge, and unequal model routes and resource use.
This does not establish causation or general non-inferiority.
When deciding whether to retain the methodology elsewhere, look for new cases
that support its rules and for quality relative to work without it. If that
support is missing, narrow the claim or keep a project note instead of a rule.
