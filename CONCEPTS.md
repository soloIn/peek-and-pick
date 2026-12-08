# Concepts

> Shared domain vocabulary for this project — entities, named processes, and status concepts with project-specific meaning. Seeded with core domain vocabulary, then accretes as ce-compound and ce-compound-refresh process learnings; direct edits are fine. Glossary only, not a spec or catch-all.

## Preview and Pick

### Candidate Item
A caller-supplied string that the picker presents as a single selectable choice.
*Avoid: Preview Card, Gallery Entry*

A Candidate Item is either a remote content URL or plain text; its form is decided by the content itself, never by a declared type. A local file path supplied as a Candidate Item is displayed as text and is never read.

### 缓存标识
调用方随每个候选项给出的内容身份，只用于判定本地缓存是否命中，绝不随结果回传。
*Avoid: 透传标识、选中项标识*

同一个缓存标识永远指向同一份内容；内容变了就换标识，所以命中即代表内容相同，不需要再校验。它与随结果回传的透传标识是两件事：前者决定本地要不要重新下载，后者决定调用方拿回哪个 id；两者混用时界面上看不出任何异常。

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

A Session Settlement always carries a reason — one of a closed set the caller can branch on. Selecting, cancelling, timing out, being preempted by a newer session, and receiving an unrecognised session are all settlements. The reason set keeps "the user walked away" and "the system took the call away" as two reasons rather than one generic cancellation: only the second means the invocation could not live long enough, so a caller handed a single merged reason cannot tell stopping from retrying. A session that has produced no settlement is not finished — either it still holds a waiting invocation, or it has handed back its "more remain" signal to the **Continuation Session** and is suspended awaiting the next batch, holding no invocation at all. A session appears on screen only while its settlement is outstanding, or while a settled one is still dismissing itself off screen; that, and not the session's lifetime, is what keeps a stale session from surfacing as a live picker.
