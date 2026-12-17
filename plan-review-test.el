;;; plan-review-test.el --- Tests for plan-review  -*- lexical-binding: t; -*-

;;; Commentary:

;; Run with: make test

;;; Code:

(require 'ert)
(require 'plan-review)

(defconst plan-review-test--plan
  "# Enemy balance

## Goals

- Lower early damage.
* Star bullet line.

## Decisions needed

Stalfos Knight HP (table vs per-room)
Octorok trace first.
"
  "Sample plan text.")

(defconst plan-review-test--fake-agent
  "cat > /dev/null
plan=\"$1\"
printf '%s\\n' '{\"type\":\"system\",\"subtype\":\"init\",\"session_id\":\"sess-123\",\"model\":\"fake-model\"}'
printf '{\"type\":\"assistant\",\"message\":{\"content\":[{\"type\":\"text\",\"text\":\"Working.\"},{\"type\":\"tool_use\",\"name\":\"Edit\",\"input\":{\"file_path\":\"%s\"}}]}}\\n' \"$plan\"
[ -n \"$2\" ] && sleep \"$2\"
printf '\\nRevised by fake agent.\\n' >> \"$plan\"
printf '%s' '{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":false,\"result\":\"1. Added the revision line.\",\"num_turns\":2,\"duration_ms\":1500,\"total_cost_usd\":0.01,\"session_id\":\"sess-123\"}'
"
  "Shell script that imitates `claude -p --output-format stream-json'.")

(defun plan-review-test--write (root rel text)
  "Write TEXT to REL under ROOT and return the file."
  (let ((file (expand-file-name rel root)))
    (make-directory (file-name-directory file) t)
    (with-temp-file file (insert text))
    file))

(defun plan-review-test--wait-for-runs ()
  "Wait until no agent run is live or pending."
  (let ((deadline (+ (float-time) 15)))
    (while (and (or (> (hash-table-count plan-review--runs) 0) plan-review--pending)
                (< (float-time) deadline))
      (accept-process-output nil 0.05))
    (should (zerop (hash-table-count plan-review--runs)))
    (should (null plan-review--pending))))

(defmacro plan-review-test--with-project (&rest body)
  "Run BODY with `root' bound to a temporary registered project."
  (declare (indent 0) (debug t))
  `(let* ((root (file-name-as-directory (make-temp-file "plan-review-test" t)))
          (script (plan-review-test--write root "fake-agent.sh" plan-review-test--fake-agent))
          (plan-review-projects
           (list (list "demo" :root root :dirs '("plans") :exclude '("README\\.md\\'"))))
          (plan-review-backends
           (list (cons 'fake (lambda (_root file _name)
                               (list :format 'stream-json
                                     :command (list "/bin/sh" script file))))
                 (cons 'fake-slow (lambda (_root file _name)
                                    (list :format 'stream-json
                                          :command (list "/bin/sh" script file "0.3"))))
                 (cons 'fail (lambda (_root _file _name)
                               (list :format 'text
                                     :command (list "/bin/sh" "-c"
                                                    "cat >/dev/null; echo boom >&2; exit 3"))))))
          (plan-review-backend 'fake)
          (plan-review-desktop-notify nil)
          (plan-review-confirm-submit nil)
          (plan-review-advance-after-submit nil)
          (plan-review-reviewer "tester")
          (plan-review--runs (make-hash-table :test #'equal))
          (plan-review--pending nil)
          (plan-review--info-cache (make-hash-table :test #'equal)))
     (ignore script)
     (unwind-protect
         (progn ,@body)
       (dolist (buffer (buffer-list))
         (let ((name (buffer-file-name buffer)))
           (when (or (and name (string-prefix-p (file-truename root) (file-truename name)))
                     (string-prefix-p "*plan-review run:" (buffer-name buffer)))
             (with-current-buffer buffer (set-buffer-modified-p nil))
             (let ((kill-buffer-query-functions nil))
               (kill-buffer buffer)))))
       (delete-directory root t))))

(defun plan-review-test--goto-line-text (text)
  "Move to the line containing TEXT."
  (goto-char (point-min))
  (search-forward text)
  (beginning-of-line))

(defun plan-review-test--review (file)
  "Return the parsed review of FILE."
  (plan-review--read (plan-review--project-for-file file) file))

(defun plan-review-test--props (file)
  "Return the Review properties of FILE."
  (plist-get (plan-review-test--review file) :props))

(defun plan-review-test--file-text (file)
  "Return FILE's text."
  (with-temp-buffer (insert-file-contents file) (buffer-string)))

(ert-deftest plan-review-test-scan ()
  (plan-review-test--with-project
    (plan-review-test--write root "plans/a.md" "# A\n")
    (plan-review-test--write root "plans/b.org" "#+title: B\n")
    (plan-review-test--write root "plans/README.md" "# Readme\n")
    (plan-review-test--write root "plans/notes.txt" "text\n")
    (let ((files (mapcar #'file-name-nondirectory
                         (plan-review--project-plans (car (plan-review--registered-projects))))))
      (should (equal (sort files #'string<) '("a.md" "b.org"))))))

(ert-deftest plan-review-test-notes-roundtrip ()
  (plan-review-test--with-project
    (let ((file (plan-review-test--write root "plans/a.md" plan-review-test--plan)))
      (plan-review-start file)
      (should plan-review-mode)
      (should buffer-read-only)
      (plan-review-test--goto-line-text "Stalfos Knight")
      (plan-review-comment (line-beginning-position) (line-end-position) "Use per-room.")
      (plan-review-test--goto-line-text "* Star bullet")
      (plan-review-comment (line-beginning-position) (line-end-position) "Why a star bullet?")
      (plan-review-comment-general "Split this plan in two.")
      (let* ((review (plan-review-test--review file))
             (comments (plist-get review :comments)))
        (should (= (length comments) 3))
        (should (equal (plist-get (nth 0 comments) :excerpt) "Stalfos Knight HP (table vs per-room)"))
        (should (equal (plist-get (nth 0 comments) :section) "Decisions needed"))
        (should (equal (plist-get (nth 0 comments) :lines) '(10 . 10)))
        (should (equal (plist-get (nth 1 comments) :excerpt) "* Star bullet line."))
        (should (equal (plist-get (nth 1 comments) :note) "Why a star bullet?"))
        (should (null (plist-get (nth 2 comments) :lines)))
        (should (equal (plan-review--prop (plist-get review :props) "STATE") "draft")))
      (should (string-match-p "^,\\* Star bullet line\\.$"
                              (plan-review-test--file-text
                               (plan-review--sidecar-path (plan-review--project-for-file file) file))))
      (should (= (length (seq-filter (lambda (o) (overlay-get o 'plan-review))
                                     (overlays-in (point-min) (point-max))))
                 5))
      (should (string-match-p "3 notes" (substring-no-properties plan-review--header))))))

(ert-deftest plan-review-test-hand-edited-notes ()
  (plan-review-test--with-project
    (let ((file (plan-review-test--write root "plans/a.md" plan-review-test--plan)))
      (plan-review--add-comment file (list :note "Original note."))
      (let ((sidecar (plan-review--sidecar-path (plan-review--project-for-file file) file)))
        (with-current-buffer (find-file-noselect sidecar)
          (goto-char (point-min))
          ;; The first match is the heading label; the second is the note.
          (search-forward "Original note." nil nil 2)
          (replace-match "Edited by hand.")
          (save-buffer)))
      (should (equal (plist-get (car (plist-get (plan-review-test--review file) :comments)) :note)
                     "Edited by hand.")))))

(ert-deftest plan-review-test-prompt ()
  (plan-review-test--with-project
    (let* ((file (plan-review-test--write root "plans/a.md" plan-review-test--plan))
           (project (plan-review--project-for-file file))
           (prompt (plan-review-build-prompt
                    project file 'changes 2
                    (list (list :lines '(11 . 11) :section "Decisions needed"
                                :excerpt "Stalfos Knight HP (table vs per-room)" :note "Use per-room.")
                          (list :note "Split it.")))))
      (should (string-match-p "(round 2)" prompt))
      (should (string-match-p "Document: plans/a.md" prompt))
      (should (string-match-p "1\\. Lines 11, under \"Decisions needed\":" prompt))
      (should (string-match-p "   > Stalfos Knight HP" prompt))
      (should (string-match-p "   Note: Use per-room\\." prompt))
      (should (string-match-p "2\\. General note:" prompt))
      (should (string-match-p "Edit only this file: plans/a\\.md" prompt))
      (should (string-match-p "requested CHANGES" prompt)))))

(ert-deftest plan-review-test-stamps ()
  (plan-review-test--with-project
    (let* ((project (car (plan-review--registered-projects)))
           (with-h1 (plan-review-test--write root "plans/h1.md" "# Title\n\nBody\n"))
           (tight-h1 (plan-review-test--write root "plans/tight.md" "# Title\nBody\n"))
           (no-h1 (plan-review-test--write root "plans/none.md" "Body only\n"))
           (org (plan-review-test--write root "plans/o.org" "#+title: T\n\n* Heading\n")))
      (plan-review--stamp-plan project with-h1 'approve 1)
      (should (string-match-p "\\`# Title\n\n> \\*\\*Review:\\*\\* APPROVED · [0-9-]+ · round 1 · tester · notes: \\.plan-reviews/plans/h1\\.md\\.org\n\nBody\n\\'"
                              (plan-review-test--file-text with-h1)))
      (plan-review--stamp-plan project with-h1 'reject 2)
      (should (string-match-p "REJECTED · [0-9-]+ · round 2" (plan-review-test--file-text with-h1)))
      (should-not (string-match-p "APPROVED" (plan-review-test--file-text with-h1)))
      (plan-review--stamp-plan project tight-h1 'changes 1)
      (should (string-match-p "\\`# Title\n\n> \\*\\*Review:\\*\\* REVISED, awaiting re-review.*\n\nBody\n\\'"
                              (plan-review-test--file-text tight-h1)))
      (plan-review--stamp-plan project no-h1 'approve 1)
      (should (string-match-p "\\`> \\*\\*Review:\\*\\* APPROVED.*\n\nBody only\n\\'"
                              (plan-review-test--file-text no-h1)))
      (plan-review--stamp-plan project org 'approve 1)
      (should (string-match-p "\\`#\\+title: T\n#\\+REVIEW: APPROVED.*\n\n\\* Heading\n\\'"
                              (plan-review-test--file-text org))))))

(ert-deftest plan-review-test-approve-without-notes ()
  (plan-review-test--with-project
    (let ((file (plan-review-test--write root "plans/a.md" plan-review-test--plan)))
      (plan-review--set-verdict file 'approve)
      (plan-review-submit file)
      (should (zerop (hash-table-count plan-review--runs)))
      (should (equal (plan-review--prop (plan-review-test--props file) "STATE") "approved"))
      (should (string-match-p "APPROVED" (plan-review-test--file-text file)))
      (let ((row (plan-review--row (plan-review--project-for-file file) file)))
        (should (eq (plist-get row :status) 'approved))
        (should-not (plist-get row :changed)))
      (with-temp-buffer
        (insert-file-contents file)
        (goto-char (point-max))
        (insert "Later edit.\n")
        (write-region nil nil file nil 'silent))
      (should (plist-get (plan-review--row (plan-review--project-for-file file) file) :changed)))))

(ert-deftest plan-review-test-reject-finishes-locally ()
  (plan-review-test--with-project
    (let ((file (plan-review-test--write root "plans/a.md" plan-review-test--plan)))
      (plan-review--add-comment file (list :lines '(11 . 11) :note "Wrong premise."))
      (plan-review--set-verdict file 'reject)
      (plan-review-submit file)
      (should (zerop (hash-table-count plan-review--runs)))
      (should (equal (plan-review--prop (plan-review-test--props file) "STATE") "rejected"))
      (let ((text (plan-review-test--file-text file)))
        (should (string-match-p "REJECTED" text))
        (should (string-match-p "## Review outcome\n\nRejected in round 1 on [0-9-]+\\. Reviewer notes:\n\n1\\. L11: Wrong premise\\.\n\\'" text))))))

(ert-deftest plan-review-test-submit-guards ()
  (plan-review-test--with-project
    (let ((file (plan-review-test--write root "plans/a.md" plan-review-test--plan)))
      (plan-review--add-comment file (list :note "A note."))
      (should-error (plan-review-submit file) :type 'user-error)
      (plan-review--add-comment file (list :note "Another."))
      (let ((other (plan-review-test--write root "plans/b.md" plan-review-test--plan)))
        (plan-review--set-verdict other 'changes)
        (should-error (plan-review-submit other) :type 'user-error)))))

(ert-deftest plan-review-test-agent-run ()
  (plan-review-test--with-project
    (let ((file (plan-review-test--write root "plans/a.md" plan-review-test--plan)))
      (plan-review-start file)
      (plan-review-test--goto-line-text "Stalfos Knight")
      (plan-review-comment (line-beginning-position) (line-end-position) "Use per-room.")
      (plan-review-request-changes)
      (plan-review-submit)
      (should (eq (plist-get (plan-review--row (plan-review--project-for-file file) file) :status)
                  'running))
      (plan-review-test--wait-for-runs)
      (let* ((review (plan-review-test--review file))
             (props (plist-get review :props))
             (run (car (plist-get review :runs)))
             (dir (plan-review--latest-run-dir file))
             (text (plan-review-test--file-text file)))
        (should (equal (plan-review--prop props "STATE") "revised"))
        (should (equal (plan-review--prop props "SESSION_ID") "sess-123"))
        (should (equal (plan-review--prop props "RESULT_SHA1") (plan-review--file-sha1 file)))
        (should (string-match-p "Revised by fake agent\\." text))
        (should (string-match-p "> \\*\\*Review:\\*\\* REVISED, awaiting re-review" text))
        (should (equal (plan-review--prop (plist-get run :props) "STATUS") "ok"))
        (should (equal (plan-review--prop (plist-get run :props) "COST_USD") "0.0100"))
        (should (string-match-p "1\\. Added the revision line\\." (plist-get run :body)))
        (dolist (name '("before.md" "prompt.md" "output.log" "stream.log" "result.md"))
          (should (file-exists-p (expand-file-name name dir))))
        (should (string-match-p "Note: Use per-room\\."
                                (plan-review-test--file-text (expand-file-name "prompt.md" dir))))
        (should (string-match-p "→ Edit plans/a\\.md"
                                (plan-review-test--file-text (expand-file-name "output.log" dir))))
        (should (eq (plist-get (plan-review--row (plan-review--project-for-file file) file) :status)
                    'revised)))
      ;; The buffer reverted to the agent's version and stays in review mode.
      (with-current-buffer (find-buffer-visiting file)
        (should plan-review-mode)
        (should buffer-read-only)
        (should (string-match-p "Revised by fake agent" (buffer-string))))
      ;; A new note opens round 2 and clears the old verdict.
      (plan-review--add-comment file (list :note "Better. One more change."))
      (let ((props (plan-review-test--props file)))
        (should (equal (plan-review--prop props "ROUND") "2"))
        (should (equal (plan-review--prop props "STATE") "draft"))
        (should (null (plan-review--prop props "VERDICT")))
        (should (= 1 (length (plan-review--round-comments (plan-review-test--review file) 2))))))))

(ert-deftest plan-review-test-agent-failure ()
  (plan-review-test--with-project
    (let ((file (plan-review-test--write root "plans/a.md" plan-review-test--plan))
          (plan-review-backend 'fail))
      (plan-review--add-comment file (list :note "Fix it."))
      (plan-review--set-verdict file 'changes)
      (plan-review-submit file)
      (plan-review-test--wait-for-runs)
      (let* ((review (plan-review-test--review file))
             (run (car (plist-get review :runs))))
        (should (equal (plan-review--prop (plist-get review :props) "STATE") "failed"))
        (should (equal (plan-review--prop (plist-get run :props) "EXIT") "3"))
        (should-not (string-match-p "Review:" (plan-review-test--file-text file)))
        (should (string-match-p "boom" (plan-review-test--file-text
                                        (expand-file-name "output.log"
                                                          (plan-review--latest-run-dir file)))))))))

(ert-deftest plan-review-test-run-slots ()
  (plan-review-test--with-project
    (let ((plan-review-max-concurrent-runs 1)
          (plan-review-backend 'fake-slow)
          (a (plan-review-test--write root "plans/a.md" plan-review-test--plan))
          (b (plan-review-test--write root "plans/b.md" plan-review-test--plan)))
      (dolist (file (list a b))
        (plan-review--add-comment file (list :note "Fix it."))
        (plan-review--set-verdict file 'changes)
        (plan-review-submit file))
      (should (eq (plist-get (plan-review--row (plan-review--project-for-file b) b) :status) 'queued))
      (plan-review-test--wait-for-runs)
      (dolist (file (list a b))
        (should (equal (plan-review--prop (plan-review-test--props file) "STATE") "revised"))))))

(ert-deftest plan-review-test-queue-buffer ()
  (plan-review-test--with-project
    (let ((a (plan-review-test--write root "plans/a.md" plan-review-test--plan))
          (b (plan-review-test--write root "plans/b.md" "# Other plan\n")))
      (plan-review--set-verdict a 'approve)
      (plan-review-submit a)
      (unwind-protect
          (with-current-buffer (progn (plan-review-queue) (current-buffer))
            (should (derived-mode-p 'plan-review-queue-mode))
            (should (equal (mapcar #'car tabulated-list-entries) (list b)))
            (should (string-match-p "1/2 reviewed" (substring-no-properties header-line-format)))
            (plan-review-queue-cycle-filter)
            (should (eq plan-review-queue-filter 'done))
            (should (equal (mapcar #'car tabulated-list-entries) (list a)))
            (setq plan-review-queue-filter 'active))
        (kill-buffer plan-review-queue-buffer-name)))))

(ert-deftest plan-review-test-next-order ()
  (plan-review-test--with-project
    (let ((old (plan-review-test--write root "plans/old.md" "# Old\n"))
          (fresh (plan-review-test--write root "plans/fresh.md" "# Fresh\n"))
          (done (plan-review-test--write root "plans/done.md" "# Done\n")))
      (set-file-times old (time-subtract nil 86400))
      (plan-review--set-verdict done 'approve)
      (plan-review-submit done)
      (plan-review-next)
      (should (equal (plan-review--key buffer-file-name) (plan-review--key fresh)))
      (plan-review-next)
      (should (equal (plan-review--key buffer-file-name) (plan-review--key old)))
      (should-not (find-buffer-visiting fresh)))))

(ert-deftest plan-review-test-keys-need-read-only ()
  (plan-review-test--with-project
    (let ((file (plan-review-test--write root "plans/a.md" plan-review-test--plan)))
      (plan-review-start file)
      (should (eq (key-binding "x") 'plan-review-request-changes))
      (should (eq (key-binding "c") 'plan-review-comment))
      (plan-review-edit)
      (should-not buffer-read-only)
      (should (eq (key-binding "x") 'self-insert-command))
      (plan-review-start file)
      (setq buffer-read-only nil)
      (should (eq (key-binding "c") 'self-insert-command)))))

(ert-deftest plan-review-test-evil-keys ()
  (skip-unless (require 'evil nil t))
  (plan-review-test--with-project
    (let ((file (plan-review-test--write root "plans/a.md" plan-review-test--plan)))
      (plan-review-start file)
      (evil-local-mode 1)
      (evil-normal-state)
      (should (eq (key-binding "x") 'plan-review-request-changes))
      (should (eq (key-binding "S") 'plan-review-submit))
      (setq buffer-read-only nil)
      (should (eq (key-binding "x") 'evil-delete-char)))))

(provide 'plan-review-test)
;;; plan-review-test.el ends here
