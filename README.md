# plan-review

Review AI-generated planning documents in Emacs. Add notes, set a verdict,
and submit the notes to a headless agent that revises the plan while you
move to the next one.

## Start

1. `SPC o r q` opens the queue (or `M-x plan-review-queue`).
2. `RET` opens the top plan read-only.
3. `c` adds a note on the line (or the visual selection). `C` adds a note about the whole plan.
4. `x` requests changes (or `a` approves, `X` rejects).
5. `S` submits. The agent runs in the background and the next plan opens.
6. The queue shows the plan as `revised` when the agent is done. Open it, press `d` to see the diff, then review it again.

## The loop

| Verdict | Notes | What `S` does |
|---|---|---|
| approve | none | Emacs stamps the plan `APPROVED`. No agent. |
| approve | 1+ | Agent applies the notes as small edits, then Emacs stamps `APPROVED`. |
| changes | 1+ (required) | Agent revises the plan, then Emacs stamps `REVISED, awaiting re-review`. |
| reject | any | Emacs stamps `REJECTED` and appends your notes under `Review outcome`. No agent. |

The stamp is one line under the plan's H1, so later agents see the status:

```
> **Review:** APPROVED · 2026-09-26 · round 1 · scawful · notes: .plan-reviews/Docs/Planning/Plans/foo.md.org
```

A new note or verdict on a finished plan starts the next round. The prompt
only contains notes from the current round.

## Keys

In a plan under review (read-only; `i` makes it editable and turns the keys off):

| Key | Action |
|---|---|
| `c` | Note on current line, or on the visual selection |
| `C` | General note |
| `a` / `x` / `X` | Verdict: approve / changes / reject |
| `D` | Defer and open the next plan |
| `S` | Submit |
| `J` | Next plan |
| `o` | Toggle the notes file (side window) |
| `d` | Diff the last agent run (`C-u d` for Ediff) |
| `i` | Edit the plan (leave review mode) |
| `q` | Back to the queue |
| `?` | Menu with all commands |

In the queue: `RET` review, `a`/`x`/`X`/`D` verdict, `C` general note,
`S` submit, `J` next, `d` diff, `L` run output, `o` notes, `R` resume the
Claude session in vterm, `f` cycle filter (active, done, all), `P` pick
project, `r` refresh.

Spacemacs leader: `SPC o r q` queue, `SPC o r r` review this file,
`SPC o r n` next, `SPC o r c` note, `SPC o r C` general note, `SPC o r s`
submit, `SPC o r m` menu.

## Files

All review data lives under `<project root>/.plan-reviews/`, mirroring the
plan's path:

- `Docs/Planning/Plans/foo.md.org`: notes, verdict, state, and a log of runs (Org; safe to edit by hand).
- `Docs/Planning/Plans/foo.md.runs/<timestamp>/`: `prompt.md`, `before.md` (the plan as reviewed), `output.log`, `stream.log`, `result.md`.

## Configure

```elisp
;; Add a project.  "dir/**" searches recursively.
(add-to-list 'plan-review-projects
             '("afs" :root "~/src/runtime/afs/" :dirs ("docs/plans")))

(setq plan-review-claude-model "sonnet"      ; nil = CLI default
      plan-review-max-concurrent-runs 3
      plan-review-backend 'claude)           ; or 'codex
```

Default Claude command:

```
claude -p --output-format stream-json --verbose --permission-mode acceptEdits \
  -n "plan-review: <file>" --allowedTools Read,Edit,Write,Glob,Grep \
  --disallowedTools Bash --strict-mcp-config
```

The prompt tells the agent to edit only the plan file. Tool limits block
shell commands, but nothing sandboxes file writes to that one file; check
`d` (diff) and `git status` after a run.

## Test

```
make test      # ERT suite, includes a fake-agent end-to-end run
make compile   # byte-compile with warnings as errors
```
