# Concepts

> Shared domain vocabulary for this project — entities, named processes, and status concepts with project-specific meaning. Seeded with core domain vocabulary, then accretes as ce-compound and ce-compound-refresh process learnings; direct edits are fine. Glossary only, not a spec or catch-all.

## Preview and Pick

### Candidate Item
A caller-supplied string that the picker presents as a single selectable choice.
*Avoid: Preview Card, Gallery Entry*

A Candidate Item is either a remote content URL or plain text; its form is decided by the content itself, never by a declared type. A local file path supplied as a Candidate Item is displayed as text and is never read.

### Confirm State
The single screen a user lands on after choosing a Candidate Item, before the result returns to the calling workflow.
*Avoid: Confirmation Dialog, Review Step*

The Confirm State restates only the chosen item and its name, and carries exactly one primary exit plus a return-to-browse action. It introduces no information the browsing surface had not already shown.

### Continuation Session
The caller-owned handoff that lets one picker run span several invocations.
*Avoid: Pagination State, Batch Cursor*

A Continuation Session is identified by a caller-supplied identifier and carries whatever "more remain" signal the caller provides. The picker retains the session so the next invocation resumes at the same position; it never decides on its own when another batch should be requested.

### Session Settlement
The single exit that ends a session and resumes the waiting invocation exactly once.
*Avoid: Dismissal, Cleanup*

A Session Settlement always carries a reason — one of a closed set the caller can branch on. Selecting, cancelling, timing out, being preempted by a newer session, and receiving an unrecognised session are all settlements; a session that has produced no settlement is still holding a waiting invocation. A session is presentable only while a settlement is still outstanding, which is what keeps a stale session from surfacing as a live picker.
