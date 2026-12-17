;;; plan-review.el --- Review AI-generated plans and send notes to an agent  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 scawful
;; Author: scawful
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1") (transient "0.4.0"))
;; Keywords: tools, convenience, outlines

;;; Commentary:

;; A fast review loop for AI-generated planning documents.
;;
;; 1. `plan-review-queue' lists plans from `plan-review-projects', most
;;    actionable and newest first.
;; 2. RET opens a plan read-only in `plan-review-mode'.  Single keys add
;;    a note on the line or region (c), a general note (C), and a verdict
;;    (a approve, x changes, X reject, D defer).
;; 3. S submits.  Notes live in a sidecar Org file under
;;    <project>/.plan-reviews/.  A headless agent (`claude -p' by
;;    default) revises the plan in the background while J opens the next
;;    plan.
;; 4. When the agent finishes, the plan shows as "revised" in the queue.
;;    d diffs the agent's edit against the reviewed version.
;;
;; Approve with no notes, and every reject, finish in Emacs without an
;; agent: the plan gets a "> **Review:**" stamp line.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'seq)
(require 'tabulated-list)
(require 'transient)
(require 'ansi-color)

(declare-function evil-define-minor-mode-key "evil-core")
(declare-function evil-exit-visual-state "evil-states")
(declare-function evil-set-initial-state "evil-core")
(declare-function evil-normalize-keymaps "evil-core")
(declare-function vterm "vterm")
(declare-function vterm-send-string "vterm")
(declare-function vterm-send-return "vterm")

;;;; Customization

(defgroup plan-review nil
  "Review AI-generated planning documents and send notes to an agent."
  :group 'tools
  :prefix "plan-review-")

(defcustom plan-review-projects
  '(("oracle-of-secrets"
     :root "~/src/hobby/oracle-of-secrets/"
     :dirs ("Docs/Planning/Plans" "Docs/Planning/Reviews"
            "Docs/Planning/Sketches" "Docs/Planning")
     :exclude ("README\\.md\\'" "story_canon_beat_sheet\\.md\\'")
     :instructions "Story, lore, and dialogue claims must agree with \
Docs/Planning/story_canon_beat_sheet.md. It overrides other planning documents.")
    ("yaze"
     :root "~/src/hobby/yaze/"
     :dirs ("docs/internal/plans" "docs/plans")
     :exclude ("README\\.md\\'"))
    ("src-docs"
     :root "~/src/docs/"
     :dirs ("internal/plans")))
  "Projects whose planning documents appear in the review queue.
Each entry is (NAME . PLIST).  PLIST keys:
  :root          Project root.  The agent runs in this directory.
  :dirs          Plan directories relative to :root.  A directory that
                 ends in \"/**\" is searched recursively.
  :exclude       Regexps matched against paths relative to :root.
  :instructions  Extra text added to every agent prompt for the project.
  :backend       Backend symbol that overrides `plan-review-backend'."
  :type '(alist :key-type string :value-type plist))

(defcustom plan-review-file-regexp "\\.\\(?:md\\|markdown\\|org\\)\\'"
  "Regexp for plan file names."
  :type 'regexp)

(defcustom plan-review-directory-name ".plan-reviews"
  "Directory under each project root that holds review notes and runs."
  :type 'string)

(defcustom plan-review-reviewer (user-login-name)
  "Reviewer name written into plan stamps."
  :type 'string)

(defcustom plan-review-backend 'claude
  "Default backend, a key in `plan-review-backends'."
  :type 'symbol)

(defcustom plan-review-backends
  '((claude . plan-review-claude-command)
    (codex . plan-review-codex-command))
  "Alist of backend symbol to command builder.
A builder is called with PROJECT-ROOT, PLAN-FILE, and RUN-NAME.  It
returns a plist (:command ARGV :format FORMAT).  FORMAT is
`stream-json' for Claude Code stream JSON, or `text'.  The prompt is
sent on stdin."
  :type '(alist :key-type symbol :value-type function))

(defcustom plan-review-claude-program "claude"
  "Claude Code executable."
  :type 'string)

(defcustom plan-review-claude-model nil
  "Model passed to `claude --model', or nil for the CLI default."
  :type '(choice (const :tag "CLI default" nil) string))

(defcustom plan-review-claude-permission-mode "acceptEdits"
  "Value for `claude --permission-mode'."
  :type 'string)

(defcustom plan-review-claude-allowed-tools "Read,Edit,Write,Glob,Grep"
  "Value for `claude --allowedTools', or nil to omit the flag."
  :type '(choice (const nil) string))

(defcustom plan-review-claude-disallowed-tools "Bash"
  "Value for `claude --disallowedTools', or nil to omit the flag."
  :type '(choice (const nil) string))

(defcustom plan-review-claude-extra-args '("--strict-mcp-config")
  "Extra arguments for Claude Code.
The default loads no MCP servers, so runs start faster."
  :type '(repeat string))

(defcustom plan-review-codex-program "codex"
  "Codex CLI executable."
  :type 'string)

(defcustom plan-review-codex-args '("exec" "--sandbox" "workspace-write" "-")
  "Arguments for the Codex CLI.  The prompt arrives on stdin."
  :type '(repeat string))

(defcustom plan-review-max-concurrent-runs 3
  "Maximum agent runs at once.  Later submissions wait in a queue."
  :type 'natnum)

(defcustom plan-review-confirm-submit t
  "When non-nil, ask before starting an agent run."
  :type 'boolean)

(defcustom plan-review-advance-after-submit t
  "When non-nil, open the next plan after submitting from a plan buffer."
  :type 'boolean)

(defcustom plan-review-stamp-plans t
  "When non-nil, write a review status line into the plan after a verdict."
  :type 'boolean)

(defcustom plan-review-desktop-notify (and (executable-find "terminal-notifier") t)
  "When non-nil, post a desktop notification when a run finishes."
  :type 'boolean)

(defcustom plan-review-excerpt-max-chars 600
  "Maximum characters of plan text quoted with each note."
  :type 'natnum)

(defcustom plan-review-extra-instructions nil
  "Extra text added to every agent prompt, or nil."
  :type '(choice (const nil) string))

(defcustom plan-review-verdict-instructions
  '((approve . "The reviewer APPROVED this plan. Apply the notes below as small, \
local edits. Do not restructure the plan.")
    (changes . "The reviewer requested CHANGES. Revise the plan so that every \
note below is addressed. Leave sections that no note mentions unchanged unless \
a note requires the change."))
  "Instruction paragraph for each verdict that starts an agent run."
  :type '(alist :key-type symbol :value-type string))

(defcustom plan-review-rules
  '("Edit only this file: {file}. Do not create, move, rename, or delete other files. Do not implement the plan."
    "Read other repository files only when a note requires it."
    "Line numbers refer to the reviewed version. Use each quoted excerpt to find its location."
    "Do not add or change a line that starts with \"> **Review:**\" or \"#+REVIEW:\". The review tool maintains it."
    "If a note needs information you cannot confirm from this repository, add it under an \"Open questions\" heading instead of guessing."
    "Finish your reply with one line per note number: what you changed, or why you changed nothing.")
  "Rules appended to every agent prompt.  {file} expands to the plan path."
  :type '(repeat string))

(defcustom plan-review-queue-buffer-name "*Plan Review*"
  "Name of the review queue buffer."
  :type 'string)

;;;; Faces

(defface plan-review-anchor
  '((((class color) (background dark)) :background "#2b3040" :extend t)
    (((class color) (background light)) :background "#fff4c2" :extend t)
    (t :underline t))
  "Face for plan text that has a review note.")

(defface plan-review-note
  '((t :inherit font-lock-doc-face :slant italic))
  "Face for review notes shown inside the plan.")

(defface plan-review-state-revised '((t :inherit warning :weight bold))
  "Face for plans the agent revised.")
(defface plan-review-state-failed '((t :inherit error))
  "Face for failed or interrupted runs.")
(defface plan-review-state-draft '((t :inherit font-lock-string-face))
  "Face for plans with unsubmitted notes.")
(defface plan-review-state-new '((t :inherit font-lock-keyword-face))
  "Face for plans with no review yet.")
(defface plan-review-state-running '((t :inherit font-lock-builtin-face))
  "Face for running or queued runs.")
(defface plan-review-state-approved '((t :inherit success))
  "Face for approved plans.")
(defface plan-review-state-done '((t :inherit shadow))
  "Face for rejected or deferred plans.")

;;;; States

(defconst plan-review-states
  '((revised     0 plan-review-state-revised  "agent revised it; review again")
    (failed      1 plan-review-state-failed   "agent run failed")
    (interrupted 1 plan-review-state-failed   "run stopped when Emacs exited")
    (draft       2 plan-review-state-draft    "notes not submitted")
    (new         3 plan-review-state-new      "no review yet")
    (running     4 plan-review-state-running  "agent is working")
    (queued      5 plan-review-state-running  "waiting for a run slot")
    (deferred    6 plan-review-state-done     "skipped for later")
    (approved    7 plan-review-state-approved "approved")
    (rejected    8 plan-review-state-done     "rejected"))
  "Review states: (STATE RANK FACE DESCRIPTION).  Lower RANK sorts first.")

(defconst plan-review--actionable '(revised failed interrupted draft new)
  "States that `plan-review-next' opens.")

(defconst plan-review--filters
  '((active revised failed interrupted draft new running queued)
    (done approved rejected deferred)
    (all))
  "Queue filters: (NAME . STATES).  An empty STATES list shows all.")

(defvar plan-review-queue-filter 'active
  "Current queue filter, a key in `plan-review--filters'.")

(defvar plan-review--queue-project nil
  "Project name the queue is limited to, or nil for all.")

;;;; Projects and paths

(cl-defstruct (plan-review-project (:constructor plan-review--project-create)
                                   (:copier nil))
  name root dirs exclude instructions backend)

(defun plan-review--registered-projects ()
  "Return `plan-review-projects' as project structs."
  (mapcar (lambda (entry)
            (let ((props (cdr entry)))
              (plan-review--project-create
               :name (car entry)
               :root (file-name-as-directory (expand-file-name (plist-get props :root)))
               :dirs (plist-get props :dirs)
               :exclude (plist-get props :exclude)
               :instructions (plist-get props :instructions)
               :backend (plist-get props :backend))))
          plan-review-projects))

(defun plan-review--key (file)
  "Return a canonical key for FILE."
  (file-truename (expand-file-name file)))

(defun plan-review--project-for-file (file)
  "Return the registered project containing FILE, or an ad-hoc project.
An ad-hoc project is rooted at the enclosing Git checkout."
  (let* ((true (plan-review--key file))
         (matches (seq-filter
                   (lambda (project)
                     (string-prefix-p (file-truename (plan-review-project-root project)) true))
                   (plan-review--registered-projects))))
    (or (car (sort matches (lambda (a b)
                             (> (length (plan-review-project-root a))
                                (length (plan-review-project-root b))))))
        (let ((root (file-name-as-directory
                     (expand-file-name (or (locate-dominating-file file ".git")
                                           (file-name-directory file))))))
          (plan-review--project-create
           :name (file-name-nondirectory (directory-file-name root))
           :root root)))))

(defun plan-review--rel (project file)
  "Return FILE relative to PROJECT's root."
  (file-relative-name (plan-review--key file)
                      (file-truename (plan-review-project-root project))))

(defun plan-review--store-dir (project)
  "Return PROJECT's review directory."
  (expand-file-name plan-review-directory-name (plan-review-project-root project)))

(defun plan-review--sidecar-path (project file)
  "Return the review notes file for FILE in PROJECT."
  (expand-file-name (concat (plan-review--rel project file) ".org")
                    (plan-review--store-dir project)))

(defun plan-review--runs-path (project file)
  "Return the directory that holds agent runs for FILE in PROJECT."
  (expand-file-name (concat (plan-review--rel project file) ".runs")
                    (plan-review--store-dir project)))

(defun plan-review--plan-from-sidecar (path)
  "Return the plan file that the notes file PATH belongs to, or nil."
  (let ((marker (concat "/" plan-review-directory-name "/")))
    (when (and (string-suffix-p ".org" path)
               (string-match (regexp-quote marker) path))
      (expand-file-name (substring path (match-end 0) -4)
                        (substring path 0 (1+ (match-beginning 0)))))))

(defun plan-review--excluded-p (project file)
  "Return non-nil when FILE is excluded from PROJECT's queue."
  (let ((rel (file-relative-name file (plan-review-project-root project))))
    (or (string-prefix-p ".#" (file-name-nondirectory file))
        (string-prefix-p (file-name-as-directory plan-review-directory-name) rel)
        (seq-some (lambda (re) (string-match-p re rel))
                  (plan-review-project-exclude project)))))

(defun plan-review--project-plans (project)
  "Return plan files for PROJECT."
  (let ((root (plan-review-project-root project))
        files)
    (dolist (spec (plan-review-project-dirs project))
      (let* ((recursive (string-suffix-p "/**" spec))
             (dir (expand-file-name (if recursive (substring spec 0 -3) spec) root)))
        (when (file-directory-p dir)
          (dolist (file (if recursive
                            (directory-files-recursively dir plan-review-file-regexp)
                          (directory-files dir t plan-review-file-regexp)))
            (when (and (file-regular-p file)
                       (not (plan-review--excluded-p project file)))
              (push file files))))))
    (delete-dups (nreverse files))))

;;;; Plan files

(defun plan-review--file-sha1 (file)
  "Return the SHA-1 of FILE's bytes."
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (insert-file-contents-literally file)
    (secure-hash 'sha1 (current-buffer))))

(defun plan-review--extract-title (org)
  "Return the title of the plan in the current buffer.
ORG non-nil means the buffer holds Org text."
  (let ((case-fold-search t)
        (limit (save-excursion (goto-char (point-min)) (forward-line 40) (point))))
    (save-excursion
      (goto-char (point-min))
      (cond
       ((re-search-forward "^#\\+title:[ \t]*\\(.+\\)$" limit t)
        (match-string-no-properties 1))
       ((and (not org)
             (progn (goto-char (point-min))
                    (re-search-forward "^#[ \t]+\\(.+?\\)[ \t#]*$" limit t)))
        (match-string-no-properties 1))
       ((and org
             (progn (goto-char (point-min))
                    (re-search-forward "^\\*+[ \t]+\\(.+\\)$" limit t)))
        (match-string-no-properties 1))))))

(defvar plan-review--info-cache (make-hash-table :test #'equal)
  "Plan file to cached info plist, keyed by file and checked by mtime.")

(defun plan-review--plan-info (file)
  "Return (:title :lines :sha1 :mtime :size) for FILE."
  (let* ((attrs (file-attributes file))
         (mtime (file-attribute-modification-time attrs))
         (size (file-attribute-size attrs))
         (cached (gethash file plan-review--info-cache)))
    (if (and cached
             (equal (plist-get cached :mtime) mtime)
             (equal (plist-get cached :size) size))
        cached
      (let ((info (with-temp-buffer
                    (insert-file-contents file)
                    (list :mtime mtime :size size
                          :title (plan-review--extract-title (string-suffix-p ".org" file))
                          :lines (count-lines (point-min) (point-max))
                          :sha1 (plan-review--file-sha1 file)))))
        (puthash file info plan-review--info-cache)
        info))))

;;;; Sidecar parsing

(defun plan-review--escape (text)
  "Escape TEXT for an Org example or source block."
  (replace-regexp-in-string "^\\([ \t]*\\)\\(,*\\*\\|,*#\\+\\)" "\\1,\\2" text))

(defun plan-review--unescape (text)
  "Undo `plan-review--escape' on TEXT."
  (replace-regexp-in-string "^\\([ \t]*\\),\\(,*\\*\\|,*#\\+\\)" "\\1\\2" text))

(defun plan-review--parse-entries (text)
  "Parse Org TEXT into entries (:level :title :props :body)."
  (with-temp-buffer
    (insert text)
    (goto-char (point-min))
    (let ((case-fold-search t)
          entries)
      (while (re-search-forward "^\\(\\*+\\)[ \t]+\\(.*?\\)[ \t]*$" nil t)
        (let* ((level (length (match-string 1)))
               (title (match-string-no-properties 2))
               (start (min (point-max) (1+ (point))))
               (end (save-excursion
                      (if (re-search-forward "^\\*+[ \t]" nil t)
                          (match-beginning 0)
                        (point-max))))
               (body-start start)
               props)
          (goto-char start)
          (when (looking-at "[ \t]*:PROPERTIES:[ \t]*$")
            (forward-line 1)
            (while (and (< (point) end) (not (looking-at "[ \t]*:END:")))
              (when (looking-at "[ \t]*:\\([^: \t\n]+\\):[ \t]*\\(.*?\\)[ \t]*$")
                (push (cons (upcase (match-string-no-properties 1))
                            (match-string-no-properties 2))
                      props))
              (forward-line 1))
            (forward-line 1)
            (setq body-start (min (point) end)))
          (push (list :level level :title title :props (nreverse props)
                      :body (string-trim (buffer-substring-no-properties body-start end)))
                entries)
          (goto-char end)))
      (nreverse entries))))

(defun plan-review--prop (props key)
  "Return KEY from the property alist PROPS, or nil when empty."
  (let ((value (cdr (assoc key props))))
    (and value (not (string-empty-p value)) value)))

(defun plan-review--prop-number (props key default)
  "Return KEY from PROPS as a number, or DEFAULT."
  (let ((value (plan-review--prop props key)))
    (if value (string-to-number value) default)))

(defun plan-review--verdict (props)
  "Return the verdict symbol stored in PROPS, or nil."
  (when-let ((value (plan-review--prop props "VERDICT")))
    (intern value)))

(defun plan-review--parse-lines (value)
  "Parse a LINES property VALUE like \"42\" or \"42-47\"."
  (when (and value (string-match "\\`\\([0-9]+\\)\\(?:-\\([0-9]+\\)\\)?\\'" value))
    (let ((beg (string-to-number (match-string 1 value))))
      (cons beg (if (match-string 2 value)
                    (string-to-number (match-string 2 value))
                  beg)))))

(defun plan-review--entry-to-comment (entry)
  "Convert a parsed Comments ENTRY into a note plist."
  (let* ((props (plist-get entry :props))
         (body (plist-get entry :body))
         (case-fold-search t)
         excerpt
         (note body))
    (when (string-match "^[ \t]*#\\+begin_example[ \t]*\n\\(\\(?:.*\n\\)*?\\)[ \t]*#\\+end_example[ \t]*$" body)
      (setq excerpt (plan-review--unescape (string-trim-right (match-string 1 body) "\n"))
            note (string-trim (concat (substring body 0 (match-beginning 0))
                                      (substring body (match-end 0))))))
    (list :round (plan-review--prop-number props "ROUND" 1)
          :lines (plan-review--parse-lines (plan-review--prop props "LINES"))
          :section (plan-review--prop props "SECTION")
          :excerpt excerpt
          :note note)))

(defun plan-review--parse (text)
  "Parse sidecar TEXT into (:props ALIST :comments LIST :runs LIST)."
  (let (props comments runs section)
    (dolist (entry (plan-review--parse-entries text))
      (pcase (plist-get entry :level)
        (1 (setq section (plist-get entry :title))
           (when (string-match-p "\\`Review\\_>" section)
             (setq props (plist-get entry :props))))
        (2 (cond
            ((and section (string-match-p "\\`Comments\\_>" section))
             (push (plan-review--entry-to-comment entry) comments))
            ((and section (string-match-p "\\`Runs\\_>" section))
             (push entry runs))))))
    (list :props props :comments (nreverse comments) :runs (nreverse runs))))

(defun plan-review--sidecar-text (path)
  "Return the text of the notes file PATH, preferring a live buffer."
  (let ((buffer (find-buffer-visiting path)))
    (cond
     (buffer (with-current-buffer buffer
               (save-restriction
                 (widen)
                 (buffer-substring-no-properties (point-min) (point-max)))))
     ((file-exists-p path)
      (with-temp-buffer
        (insert-file-contents path)
        (buffer-string))))))

(defun plan-review--read (project file)
  "Return the parsed review of FILE in PROJECT, or nil."
  (when-let ((text (plan-review--sidecar-text (plan-review--sidecar-path project file))))
    (plan-review--parse text)))

(defun plan-review--round-comments (review round)
  "Return REVIEW's notes for ROUND."
  (seq-filter (lambda (c) (= (plist-get c :round) round))
              (plist-get review :comments)))

;;;; Sidecar writing

(defvar-local plan-review--plan-file nil
  "Plan file that a notes or run buffer belongs to.")
(put 'plan-review--plan-file 'permanent-local t)

(defun plan-review--timestamp ()
  "Return an inactive Org timestamp for now."
  (format-time-string "[%Y-%m-%d %a %H:%M]"))

(defun plan-review--sidecar-template (project file)
  "Return initial notes text for FILE in PROJECT."
  (concat
   (format "#+title: Review of %s\n#+startup: showall\n\n" (file-name-nondirectory file))
   "* Review\n:PROPERTIES:\n"
   (format ":PLAN: %s\n:PROJECT: %s\n:STATE: draft\n:ROUND: 1\n"
           (plan-review--rel project file) (plan-review-project-name project))
   ":END:\n\n* Comments\n\n* Runs\n"))

(defvar plan-review--saving nil
  "Non-nil while plan-review saves a notes file itself.")

(defun plan-review--sidecar-saved ()
  "Refresh plan buffers after the user saves a notes file."
  (when (and plan-review--plan-file (not plan-review--saving))
    (plan-review--after-change plan-review--plan-file)))

(defun plan-review--sidecar-buffer (project file)
  "Return a buffer visiting the notes file for FILE in PROJECT."
  (let* ((path (plan-review--sidecar-path project file))
         (buffer (or (find-buffer-visiting path)
                     (let ((inhibit-message t))
                       (find-file-noselect path t)))))
    (with-current-buffer buffer
      (when (and (not (buffer-modified-p))
                 (file-exists-p path)
                 (not (verify-visited-file-modtime buffer)))
        (let ((inhibit-read-only t))
          (save-restriction
            (widen)
            (let ((buffer-file-name nil)
                  (buffer-file-truename nil))
              (erase-buffer)
              (insert-file-contents path)))
          (set-visited-file-modtime)
          (set-buffer-modified-p nil)))
      (setq plan-review--plan-file (expand-file-name file))
      ;; Emacs marks a buffer read-only when its directory is missing;
      ;; `plan-review--save-sidecar' creates the directory on first save.
      (unless (file-exists-p path)
        (setq buffer-read-only nil))
      (when (zerop (buffer-size))
        (insert (plan-review--sidecar-template project file))
        (set-buffer-modified-p nil))
      (add-hook 'after-save-hook #'plan-review--sidecar-saved nil t))
    buffer))

(defun plan-review--save-sidecar ()
  "Save the current notes buffer, creating its directory."
  (make-directory (file-name-directory buffer-file-name) t)
  (let ((save-silently t)
        (inhibit-message t)
        (plan-review--saving t))
    (save-buffer)))

(defmacro plan-review--with-sidecar (project file &rest body)
  "Run BODY in the notes buffer for FILE in PROJECT, then save it."
  (declare (indent 2) (debug t))
  (let ((result (make-symbol "result")))
    `(with-current-buffer (plan-review--sidecar-buffer ,project ,file)
       (let ((,result (save-excursion (save-restriction (widen) ,@body))))
         (plan-review--save-sidecar)
         ,result))))

(defun plan-review--section-bounds (title)
  "Return (BEG . END) of the top-level heading TITLE, or nil."
  (save-excursion
    (goto-char (point-min))
    (let ((case-fold-search nil))
      (when (re-search-forward (concat "^\\*[ \t]+" (regexp-quote title) "\\_>.*$") nil t)
        (let ((beg (match-beginning 0)))
          (cons beg (if (re-search-forward "^\\*[ \t]" nil t)
                        (match-beginning 0)
                      (point-max))))))))

(defun plan-review--ensure-section (title)
  "Return bounds of the top-level heading TITLE, creating it at the end."
  (or (plan-review--section-bounds title)
      (save-excursion
        (goto-char (point-max))
        (unless (bolp) (insert "\n"))
        (insert "\n* " title "\n")
        (plan-review--section-bounds title))))

(defun plan-review--drawer-bounds (heading-pos)
  "Return (BEG . END) of the property lines after the heading at HEADING-POS.
Create an empty drawer when there is none."
  (save-excursion
    (goto-char heading-pos)
    (end-of-line)
    (if (eobp) (insert "\n") (forward-line 1))
    (unless (looking-at "[ \t]*:PROPERTIES:[ \t]*$")
      (insert ":PROPERTIES:\n:END:\n")
      (forward-line -2))
    (let ((beg (line-beginning-position 2)))
      (re-search-forward "^[ \t]*:END:[ \t]*$")
      (cons beg (match-beginning 0)))))

(defun plan-review--drawer-put (heading-pos key value)
  "Set KEY to VALUE in the drawer of the heading at HEADING-POS.
A nil VALUE deletes KEY."
  (save-excursion
    (let* ((bounds (plan-review--drawer-bounds heading-pos))
           (end (copy-marker (cdr bounds)))
           (case-fold-search t))
      (goto-char (car bounds))
      (if (re-search-forward (format "^[ \t]*:%s:.*\n" (regexp-quote key)) end t)
          (replace-match (if value (format ":%s: %s\n" key value) "") t t)
        (when value
          (goto-char end)
          (insert (format ":%s: %s\n" key value))))
      (set-marker end nil))))

(defun plan-review--put (key value)
  "Set KEY to VALUE on the Review heading of the current notes buffer."
  (plan-review--drawer-put (car (plan-review--ensure-section "Review"))
                           key (and value (format "%s" value))))

(defun plan-review--buffer-review ()
  "Parse the current notes buffer."
  (plan-review--parse (buffer-substring-no-properties (point-min) (point-max))))

(defun plan-review--insert-entry (section text)
  "Append TEXT as the last entry of the top-level SECTION."
  (let ((bounds (plan-review--ensure-section section)))
    (goto-char (cdr bounds))
    (skip-chars-backward " \t\n")
    (insert "\n\n" (string-trim-right text "\n"))
    (unless (looking-at "\n") (insert "\n"))))

(defun plan-review--sanitize (text)
  "Keep lines of TEXT from being read as Org headings."
  (replace-regexp-in-string "^\\*" " *" text))

(defun plan-review--format-lines (lines)
  "Format the line range LINES."
  (if (= (car lines) (cdr lines))
      (number-to-string (car lines))
    (format "%d-%d" (car lines) (cdr lines))))

(defun plan-review--truncate (text width)
  "Return TEXT on one line, cut to WIDTH characters."
  (let ((line (replace-regexp-in-string "[ \t\n]+" " " (or text ""))))
    (truncate-string-to-width (string-trim line) width nil nil "…")))

(defun plan-review--format-comment (comment)
  "Return Org text for the note plist COMMENT."
  (let ((lines (plist-get comment :lines))
        (section (plist-get comment :section))
        (excerpt (plist-get comment :excerpt))
        (note (plist-get comment :note))
        (round (plist-get comment :round)))
    (concat
     (format "** R%d · %s · %s\n" round
             (if lines (concat "L" (plan-review--format-lines lines)) "general")
             (plan-review--truncate note 60))
     ":PROPERTIES:\n"
     (format ":ROUND: %d\n" round)
     (when lines (format ":LINES: %s\n" (plan-review--format-lines lines)))
     (when section (format ":SECTION: %s\n" section))
     (format ":CREATED: %s\n" (plan-review--timestamp))
     ":END:\n"
     (when excerpt
       (concat "#+begin_example\n" (plan-review--escape excerpt) "\n#+end_example\n"))
     (plan-review--sanitize note)
     "\n")))

;;;; Review rounds and states

(defvar plan-review--runs (make-hash-table :test #'equal)
  "Plan key to agent process.")

(defvar plan-review--pending nil
  "Plan files waiting for a run slot, oldest first.")

(defun plan-review--running-p (file)
  "Return non-nil when an agent run for FILE is live."
  (let ((process (gethash (plan-review--key file) plan-review--runs)))
    (and process (process-live-p process))))

(defun plan-review--queued-p (file)
  "Return non-nil when FILE waits for a run slot."
  (let ((key (plan-review--key file)))
    (seq-some (lambda (pending) (equal (plan-review--key pending) key))
              plan-review--pending)))

(defun plan-review--active-p (file)
  "Return non-nil when FILE is running or queued."
  (or (plan-review--running-p file) (plan-review--queued-p file)))

(defun plan-review--live-run-count ()
  "Return the number of live agent runs."
  (let ((count 0))
    (maphash (lambda (_key process) (when (process-live-p process) (cl-incf count)))
             plan-review--runs)
    count))

(defun plan-review--status (file props)
  "Return the review state symbol for FILE with Review PROPS."
  (cond
   ((plan-review--running-p file) 'running)
   ((plan-review--queued-p file) 'queued)
   ((null props) 'new)
   (t (let ((state (or (plan-review--prop props "STATE") "draft")))
        (if (member state '("running" "queued"))
            'interrupted
          (let ((symbol (intern state)))
            (if (assq symbol plan-review-states) symbol 'draft)))))))

(defun plan-review--changed-p (props info)
  "Return non-nil when the plan changed since the last recorded hash.
PROPS are Review properties and INFO is plan info."
  (let ((reference (or (plan-review--prop props "RESULT_SHA1")
                       (plan-review--prop props "REVIEWED_SHA1"))))
    (and reference (not (equal reference (plist-get info :sha1))))))

(defun plan-review--begin-input (file)
  "Open the review round for a new note or verdict on FILE.
Run in the notes buffer.  Return the round number."
  (let* ((props (plist-get (plan-review--buffer-review) :props))
         (state (plan-review--prop props "STATE"))
         (round (plan-review--prop-number props "ROUND" 1)))
    (when (plan-review--active-p file)
      (user-error "An agent run for this plan is in progress"))
    (when (member state '("revised" "approved" "rejected"))
      (setq round (1+ round))
      (plan-review--put "ROUND" round)
      (plan-review--put "VERDICT" nil))
    (plan-review--put "STATE" "draft")
    (plan-review--put "RESULT_SHA1" nil)
    (plan-review--put "REVIEWED_SHA1" (plan-review--file-sha1 file))
    (plan-review--put "UPDATED" (plan-review--timestamp))
    round))

;;;; Review mode

(defvar plan-review-mode)

(defconst plan-review--review-bindings
  '(("c" . plan-review-comment)
    ("C" . plan-review-comment-general)
    ("a" . plan-review-approve)
    ("x" . plan-review-request-changes)
    ("X" . plan-review-reject)
    ("D" . plan-review-defer)
    ("S" . plan-review-submit)
    ("J" . plan-review-next)
    ("o" . plan-review-show-notes)
    ("d" . plan-review-diff)
    ("i" . plan-review-edit)
    ("q" . plan-review-quit)
    ("?" . plan-review-dispatch))
  "Single-key review commands.  They work only while the plan is read-only.")

(defun plan-review--read-only-filter (command)
  "Return COMMAND when the current buffer is read-only."
  (and buffer-read-only command))

(defun plan-review--read-only-binding (command)
  "Return a key binding that runs COMMAND only in read-only buffers."
  `(menu-item "" ,command :filter plan-review--read-only-filter))

(defvar plan-review-mode-map
  (let ((map (make-sparse-keymap)))
    (pcase-dolist (`(,key . ,command) plan-review--review-bindings)
      (define-key map (kbd key) (plan-review--read-only-binding command)))
    map)
  "Keymap for `plan-review-mode'.")

(defvar-local plan-review--project nil
  "Project of the plan in this buffer.")
(defvar-local plan-review--saved-read-only nil
  "`buffer-read-only' before `plan-review-mode' started.")
(defvar-local plan-review--header nil
  "Header line text for `plan-review-mode'.")
(defvar-local plan-review--opened-by-us nil
  "Non-nil when plan-review opened this buffer.")
(defvar-local plan-review--active nil
  "Non-nil after `plan-review-mode' saved the buffer's read-only state.")

(defun plan-review--state-face (state)
  "Return the face for STATE."
  (nth 2 (assq state plan-review-states)))

(defun plan-review--verdict-label (verdict)
  "Return a display label for VERDICT."
  (pcase verdict
    ('approve (propertize "approve" 'face 'success))
    ('changes (propertize "changes" 'face 'warning))
    ('reject (propertize "reject" 'face 'error))
    (_ (propertize "none" 'face 'shadow))))

(defun plan-review--format-header (state round verdict count)
  "Return the review header for STATE, ROUND, VERDICT, and COUNT notes."
  (concat
   " " (propertize (symbol-name state) 'face (plan-review--state-face state))
   (format " · round %d · verdict " round) (plan-review--verdict-label verdict)
   (format " · %d note%s" count (if (= count 1) "" "s"))
   (propertize "  │ c note  C general  a approve  x changes  X reject  S submit  J next  i edit  ? menu"
               'face 'shadow)))

(defun plan-review--clear-overlays ()
  "Remove review overlays from the current buffer."
  (remove-overlays (point-min) (point-max) 'plan-review t))

(defun plan-review--find-excerpt (excerpt lines)
  "Return (BEG . END) of EXCERPT near LINES in the current buffer, or nil."
  (let* ((key (seq-find (lambda (line) (not (string-blank-p line)))
                        (split-string excerpt "\n")))
         (key (and key (string-trim key)))
         (span (if lines (- (cdr lines) (car lines)) 0))
         (target (if lines (car lines) 1))
         best best-distance)
    (when (and key (not (string-empty-p key)))
      (goto-char (point-min))
      (while (search-forward key nil t)
        (let* ((line (line-number-at-pos (match-beginning 0)))
               (distance (abs (- line target))))
          (when (or (null best) (< distance best-distance))
            (setq best (match-beginning 0) best-distance distance))))
      (when best
        (goto-char best)
        (cons (line-beginning-position)
              (progn (forward-line span) (line-end-position)))))))

(defun plan-review--locate (comment)
  "Return (BEG . END) for COMMENT in the current buffer, or nil."
  (let ((excerpt (plist-get comment :excerpt))
        (lines (plist-get comment :lines)))
    (save-excursion
      (save-restriction
        (widen)
        (or (and excerpt (plan-review--find-excerpt excerpt lines))
            (and lines
                 (<= (cdr lines) (line-number-at-pos (point-max)))
                 (progn
                   (goto-char (point-min))
                   (forward-line (1- (car lines)))
                   (cons (point)
                         (progn (forward-line (- (cdr lines) (car lines)))
                                (line-end-position))))))))))

(defun plan-review--note-display (note)
  "Return NOTE formatted for display under its anchor."
  (concat "  ✎ " (replace-regexp-in-string "\n" "\n    " note)))

(defun plan-review--draw-overlays (comments)
  "Show COMMENTS as overlays in the current plan buffer."
  (plan-review--clear-overlays)
  (let (unplaced)
    (dolist (comment comments)
      (let ((range (and (plist-get comment :lines) (plan-review--locate comment)))
            (note (plist-get comment :note)))
        (if (null range)
            (push comment unplaced)
          (let ((anchor (make-overlay (car range) (cdr range) nil t nil))
                (after (make-overlay (cdr range) (cdr range))))
            (overlay-put anchor 'plan-review t)
            (overlay-put anchor 'face 'plan-review-anchor)
            (overlay-put anchor 'help-echo note)
            (overlay-put after 'plan-review t)
            (overlay-put after 'after-string
                         (concat "\n" (propertize (plan-review--note-display note)
                                                  'face 'plan-review-note)))))))
    (when unplaced
      (let ((overlay (make-overlay (point-min) (point-min))))
        (overlay-put overlay 'plan-review t)
        (overlay-put overlay 'before-string
                     (propertize
                      (concat (mapconcat
                               (lambda (c)
                                 (plan-review--note-display
                                  (concat (when (plist-get c :lines)
                                            (format "(L%s, text moved) "
                                                    (plan-review--format-lines (plist-get c :lines))))
                                          (plist-get c :note))))
                               (nreverse unplaced) "\n")
                              "\n\n")
                      'face 'plan-review-note))))))

(defun plan-review-refresh ()
  "Redraw review notes and the header in the current plan buffer."
  (interactive)
  (when (and plan-review-mode buffer-file-name)
    (let* ((file buffer-file-name)
           (review (plan-review--read plan-review--project file))
           (props (plist-get review :props))
           (round (plan-review--prop-number props "ROUND" 1))
           (comments (plan-review--round-comments review round)))
      (setq plan-review--header
            (plan-review--format-header (plan-review--status file props) round
                                        (plan-review--verdict props) (length comments)))
      (plan-review--draw-overlays comments)
      (force-mode-line-update))))

;;;###autoload
(define-minor-mode plan-review-mode
  "Review the current plan: add notes, set a verdict, and submit.
Single keys work while the buffer is read-only:
\\{plan-review-mode-map}"
  :lighter " Review"
  :keymap plan-review-mode-map
  (cond
   ((not plan-review-mode)
    (when plan-review--active
      (setq buffer-read-only plan-review--saved-read-only
            plan-review--active nil))
    (kill-local-variable 'header-line-format)
    (plan-review--clear-overlays))
   ((not buffer-file-name)
    (setq plan-review-mode nil)
    (user-error "Plan review needs a buffer that visits a file"))
   (t
    (unless plan-review--active
      (setq plan-review--saved-read-only buffer-read-only
            plan-review--active t))
    (setq plan-review--project (plan-review--project-for-file buffer-file-name)
          buffer-read-only t
          header-line-format 'plan-review--header)
    (plan-review-refresh)))
  (when (fboundp 'evil-normalize-keymaps)
    (evil-normalize-keymaps)))

(defun plan-review--after-change (file)
  "Refresh buffers that show FILE's review."
  (let ((key (plan-review--key file)))
    (dolist (buffer (buffer-list))
      (with-current-buffer buffer
        (when (and plan-review-mode buffer-file-name
                   (equal (plan-review--key buffer-file-name) key))
          (plan-review-refresh)))))
  (plan-review--refresh-queue))

(defun plan-review--revert-plan-buffer (file)
  "Reload FILE's buffer from disk when it has no unsaved edits."
  (when-let ((buffer (find-buffer-visiting file)))
    (with-current-buffer buffer
      (unless (buffer-modified-p)
        (let ((review plan-review-mode)
              (pos (point))
              (inhibit-read-only t))
          (save-restriction
            (widen)
            (let ((buffer-file-name nil)
                  (buffer-file-truename nil))
              (erase-buffer)
              (insert-file-contents file)))
          (set-visited-file-modtime)
          (set-buffer-modified-p nil)
          (goto-char (min pos (point-max)))
          (when review
            (setq buffer-read-only t)
            (plan-review-refresh)))))))

;;;; Commands: notes and verdicts

(defun plan-review--current-plan-file (&optional noerror)
  "Return the plan file for the current buffer or queue line.
Signal an error unless NOERROR."
  (let ((file (cond
               ((derived-mode-p 'plan-review-queue-mode) (tabulated-list-get-id))
               (plan-review--plan-file)
               (buffer-file-name
                (or (plan-review--plan-from-sidecar buffer-file-name) buffer-file-name)))))
    (or file (unless noerror (user-error "No plan here")))))

(defun plan-review--ensure-review-buffer ()
  "Turn on `plan-review-mode' in the current file buffer."
  (unless buffer-file-name
    (user-error "Open a plan file first (SPC o r q lists them)"))
  (unless plan-review-mode
    (plan-review-mode 1)))

(defun plan-review--region-or-line ()
  "Return (BEG . END) of the active region or the current line."
  (if (use-region-p)
      (let ((beg (region-beginning))
            (end (region-end)))
        (when (and (> end beg) (save-excursion (goto-char end) (bolp)))
          (setq end (1- end)))
        (cons beg end))
    (cons (line-beginning-position) (line-end-position))))

(defun plan-review--read-note (prompt)
  "Read a non-empty note with PROMPT."
  (let ((note (string-trim (read-string prompt))))
    (when (string-empty-p note)
      (user-error "Empty note; nothing added"))
    note))

(defun plan-review--section-at (pos org)
  "Return the heading text above POS.  ORG non-nil means Org syntax."
  (save-excursion
    (goto-char pos)
    (end-of-line)
    (when (re-search-backward (if org "^\\*+[ \t]+\\(.+\\)$" "^#+[ \t]+\\(.+?\\)[ \t#]*$") nil t)
      (plan-review--truncate (match-string-no-properties 1) 80))))

(defun plan-review--excerpt (beg end)
  "Return the plan text between BEG and END, shortened if needed."
  (let ((text (string-trim (buffer-substring-no-properties beg end))))
    (if (> (length text) plan-review-excerpt-max-chars)
        (concat (substring text 0 plan-review-excerpt-max-chars) "\n[…]")
      text)))

(defun plan-review--add-comment (file comment)
  "Store COMMENT for FILE and return its round."
  (let ((project (plan-review--project-for-file file)))
    (prog1
        (plan-review--with-sidecar project file
          (let ((round (plan-review--begin-input file)))
            (plan-review--insert-entry "Comments"
                                       (plan-review--format-comment
                                        (plist-put comment :round round)))
            round))
      (plan-review--after-change file))))

(defun plan-review--leave-visual ()
  "Deactivate the region and Evil visual state."
  (deactivate-mark)
  (when (and (bound-and-true-p evil-local-mode)
             (fboundp 'evil-exit-visual-state)
             (eq (bound-and-true-p evil-state) 'visual))
    (evil-exit-visual-state)))

;;;###autoload
(defun plan-review-comment (beg end note)
  "Add NOTE about the plan text from BEG to END.
Interactively, use the region or the current line."
  (interactive
   (progn
     (plan-review--ensure-review-buffer)
     (let* ((range (plan-review--region-or-line))
            (first (line-number-at-pos (car range)))
            (last (line-number-at-pos (cdr range))))
       (list (car range) (cdr range)
             (plan-review--read-note
              (if (= first last)
                  (format "Note on L%d: " first)
                (format "Note on L%d-%d: " first last)))))))
  (plan-review--ensure-review-buffer)
  (let* ((org (string-suffix-p ".org" buffer-file-name))
         (text (buffer-substring-no-properties beg end))
         (round (plan-review--add-comment
                 buffer-file-name
                 (list :lines (cons (line-number-at-pos beg) (line-number-at-pos end))
                       :section (plan-review--section-at beg org)
                       :excerpt (unless (string-blank-p text) (plan-review--excerpt beg end))
                       :note note))))
    (plan-review--leave-visual)
    (message "Note added (round %d). Next: more notes, or a verdict: a approve, x changes, X reject."
             round)))

;;;###autoload
(defun plan-review-comment-general (note)
  "Add a NOTE about the whole plan."
  (interactive (list (plan-review--read-note "General note: ")))
  (let* ((file (plan-review--current-plan-file))
         (round (plan-review--add-comment file (list :note note))))
    (message "General note added (round %d)." round)))

(defun plan-review--set-verdict (file verdict)
  "Record VERDICT for FILE."
  (let* ((project (plan-review--project-for-file file))
         (round (plan-review--with-sidecar project file
                  (prog1 (plan-review--begin-input file)
                    (plan-review--put "VERDICT" (symbol-name verdict)))))
         (count (length (plan-review--round-comments (plan-review--read project file) round))))
    (plan-review--after-change file)
    (message "Verdict %s, round %d, %d note%s. Next: S submits, J opens the next plan."
             verdict round count (if (= count 1) "" "s"))))

;;;###autoload
(defun plan-review-approve ()
  "Approve the current plan."
  (interactive)
  (plan-review--set-verdict (plan-review--current-plan-file) 'approve))

;;;###autoload
(defun plan-review-request-changes ()
  "Request changes to the current plan."
  (interactive)
  (plan-review--set-verdict (plan-review--current-plan-file) 'changes))

;;;###autoload
(defun plan-review-reject ()
  "Reject the current plan."
  (interactive)
  (plan-review--set-verdict (plan-review--current-plan-file) 'reject))

;;;###autoload
(defun plan-review-defer ()
  "Skip the current plan for now.  From a plan buffer, open the next plan."
  (interactive)
  (let* ((file (plan-review--current-plan-file))
         (project (plan-review--project-for-file file)))
    (plan-review--with-sidecar project file
      (plan-review--begin-input file)
      (plan-review--put "STATE" "deferred"))
    (plan-review--after-change file)
    (message "Deferred %s." (file-name-nondirectory file))
    (when plan-review-mode
      (plan-review-next))))

;;;; Prompt

(defun plan-review--format-prompt-note (index comment)
  "Return prompt text for COMMENT numbered INDEX."
  (let ((lines (plist-get comment :lines))
        (section (plist-get comment :section))
        (excerpt (plist-get comment :excerpt)))
    (concat
     (format "%d. %s" index
             (cond
              ((null lines) "General note")
              (section (format "Lines %s, under \"%s\"" (plan-review--format-lines lines) section))
              (t (format "Lines %s" (plan-review--format-lines lines)))))
     ":\n"
     (when excerpt
       (concat (mapconcat (lambda (line) (concat "   > " line))
                          (split-string excerpt "\n") "\n")
               "\n"))
     "   Note: " (replace-regexp-in-string "\n" "\n   " (plist-get comment :note))
     "\n")))

(defun plan-review-build-prompt (project file verdict round comments)
  "Return the agent prompt for FILE in PROJECT.
VERDICT and ROUND describe the review; COMMENTS are its notes."
  (let ((rel (plan-review--rel project file))
        (index 0))
    (concat
     (format "You are revising a planning document after a human review (round %d).\n\n" round)
     (format "Document: %s\nRepository root: %s\nVerdict: %s\n\n"
             rel (plan-review-project-root project) (upcase (symbol-name verdict)))
     (or (alist-get verdict plan-review-verdict-instructions) "")
     "\n\n"
     (format "Reviewer notes (%d):\n\n" (length comments))
     (mapconcat (lambda (comment)
                  (plan-review--format-prompt-note (cl-incf index) comment))
                comments "\n")
     "\nRules:\n"
     (mapconcat (lambda (rule) (concat "- " (string-replace "{file}" rel rule)))
                plan-review-rules "\n")
     "\n"
     (when-let ((extra (plan-review-project-instructions project)))
       (concat "- " extra "\n"))
     (when plan-review-extra-instructions
       (concat "- " plan-review-extra-instructions "\n")))))

;;;; Plan stamps

(defconst plan-review--stamp-regexp "^\\(?:> \\*\\*Review:\\*\\*\\|#\\+REVIEW:\\).*$"
  "Regexp for a review stamp line in a plan.")

(defun plan-review--stamp-text (project file verdict round)
  "Return the stamp line for FILE in PROJECT after VERDICT in ROUND."
  (let ((body (format "%s · %s · round %d · %s · notes: %s"
                      (pcase verdict
                        ('approve "APPROVED")
                        ('reject "REJECTED")
                        (_ "REVISED, awaiting re-review"))
                      (format-time-string "%Y-%m-%d") round plan-review-reviewer
                      (file-relative-name (plan-review--sidecar-path project file)
                                          (plan-review-project-root project)))))
    (if (string-suffix-p ".org" file)
        (concat "#+REVIEW: " body)
      (concat "> **Review:** " body))))

(defun plan-review--insert-stamp (stamp org)
  "Insert STAMP near the top of the current buffer.  ORG selects Org syntax."
  (goto-char (point-min))
  (let ((case-fold-search nil))
    (cond
     ((re-search-forward plan-review--stamp-regexp nil t)
      (replace-match stamp t t))
     (org
      (while (and (not (eobp)) (looking-at "^#\\+[[:alnum:]_-]+:")) (forward-line 1))
      (unless (bolp) (insert "\n"))
      (insert stamp (if (bobp) "\n\n" "\n")))
     (t
      (when (looking-at "---[ \t]*\n")
        (forward-line 1)
        (when (re-search-forward "^---[ \t]*$" nil t) (forward-line 1)))
      (let ((top (point))
            (limit (save-excursion (forward-line 40) (point))))
        (if (not (re-search-forward "^#[ \t]+.+$" limit t))
            (progn (goto-char top) (insert stamp "\n\n"))
          (end-of-line)
          (if (eobp)
              (insert "\n\n" stamp "\n")
            (forward-line 1)
            (insert "\n" stamp (if (looking-at "[ \t]*$") "\n" "\n\n")))))))))

(defun plan-review--rewrite-file (file function)
  "Call FUNCTION in a buffer holding FILE's text, then atomically write FILE back."
  (let* ((target (expand-file-name file))
         (modes (file-modes target)))
    (with-temp-buffer
      (insert-file-contents target)
      (let ((coding last-coding-system-used))
        (funcall function)
        (let ((coding-system-for-write coding)
              (tmp (make-temp-file (concat target ".tmp-"))))
          (unwind-protect
              (progn
                (write-region nil nil tmp nil 'silent)
                (when modes
                  (set-file-modes tmp modes))
                (rename-file tmp target t))
            (when (file-exists-p tmp)
              (ignore-errors (delete-file tmp)))))))))

(defun plan-review--stamp-plan (project file verdict round)
  "Write the review stamp for VERDICT in ROUND into FILE."
  (let ((stamp (plan-review--stamp-text project file verdict round)))
    (plan-review--rewrite-file
     file (lambda () (plan-review--insert-stamp stamp (string-suffix-p ".org" file))))))

(defun plan-review--append-rejection (file round comments)
  "Append the reviewer's COMMENTS from ROUND to FILE as rejection reasons."
  (let ((org (string-suffix-p ".org" file))
        (index 0))
    (plan-review--rewrite-file
     file
     (lambda ()
       (goto-char (point-max))
       (skip-chars-backward " \t\n")
       (delete-region (point) (point-max))
       (insert "\n\n" (if org "* Review outcome" "## Review outcome") "\n\n"
               (format "Rejected in round %d on %s. Reviewer notes:\n\n"
                       round (format-time-string "%Y-%m-%d"))
               (mapconcat
                (lambda (comment)
                  (let ((lines (plist-get comment :lines)))
                    (format "%d. %s%s" (cl-incf index)
                            (if lines (format "L%s: " (plan-review--format-lines lines)) "")
                            (replace-regexp-in-string
                             "\n" "\n   " (plist-get comment :note)))))
                comments "\n")
               "\n")))))

;;;; Backends

(defun plan-review--program (name variable fallbacks)
  "Return the executable for NAME, trying FALLBACKS.
VARIABLE names the option that sets it."
  (or (executable-find name)
      (seq-find #'file-executable-p (mapcar #'expand-file-name fallbacks))
      (user-error "Cannot find `%s'. Set `%s'" name variable)))

(defun plan-review-claude-command (_root _file name)
  "Return the Claude Code command for a run called NAME."
  (list :format 'stream-json
        :command
        (append
         (list (plan-review--program plan-review-claude-program 'plan-review-claude-program
                                     '("~/.local/bin/claude" "/opt/homebrew/bin/claude"))
               "-p" "--output-format" "stream-json" "--verbose"
               "--permission-mode" plan-review-claude-permission-mode
               "-n" name)
         (when plan-review-claude-model
           (list "--model" plan-review-claude-model))
         (when plan-review-claude-allowed-tools
           (list "--allowedTools" plan-review-claude-allowed-tools))
         (when plan-review-claude-disallowed-tools
           (list "--disallowedTools" plan-review-claude-disallowed-tools))
         plan-review-claude-extra-args)))

(defun plan-review-codex-command (_root _file _name)
  "Return the Codex CLI command."
  (list :format 'text
        :command (cons (plan-review--program plan-review-codex-program 'plan-review-codex-program
                                             '("/opt/homebrew/bin/codex"))
                       plan-review-codex-args)))

;;;; Runs

(cl-defstruct (plan-review-run (:constructor plan-review--run-create) (:copier nil))
  file project id dir verdict round format
  (partial "") raw session result is-error cost duration)

(defun plan-review--run-buffer-name (file)
  "Return the run buffer name for FILE."
  (format "*plan-review run: %s*" (file-name-nondirectory file)))

(defvar plan-review-run-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "C-c C-k") #'plan-review-kill-run)
    (define-key map "d" #'plan-review-diff)
    (define-key map "o" #'plan-review-show-notes)
    map)
  "Keymap for `plan-review-run-mode'.")

(define-derived-mode plan-review-run-mode special-mode "Plan-Run"
  "Output of an agent run.  \\[plan-review-kill-run] stops the run."
  (setq-local truncate-lines nil)
  (visual-line-mode 1))

(defun plan-review--append (process text)
  "Append TEXT to PROCESS's buffer, following output in windows at the end."
  (when (and text (not (string-empty-p text)))
    (let ((buffer (process-buffer process)))
      (when (buffer-live-p buffer)
        (with-current-buffer buffer
          (let* ((inhibit-read-only t)
                 (mark (process-mark process))
                 (old (marker-position mark))
                 (follow (seq-filter (lambda (window) (= (window-point window) old))
                                     (get-buffer-window-list buffer nil t)))
                 (moving (= (point) old)))
            (save-excursion
              (goto-char mark)
              (insert text)
              (set-marker mark (point)))
            (when moving (goto-char mark))
            (dolist (window follow)
              (set-window-point window mark))))))))

(defun plan-review--tool-summary (run input)
  "Return a short description of tool INPUT for RUN."
  (let ((root (plan-review-project-root (plan-review-run-project run))))
    (let-alist input
      (plan-review--truncate
       (cond
        (.file_path (file-relative-name .file_path root))
        (.pattern (concat .pattern (if .path (concat " in " (file-relative-name .path root)) "")))
        (.command .command)
        (.path (file-relative-name .path root))
        (t ""))
       120))))

(defun plan-review--tool-result-text (content)
  "Return text from a tool result CONTENT."
  (cond
   ((stringp content) content)
   ((listp content) (mapconcat (lambda (part) (or (alist-get 'text part) "")) content " "))
   (t "")))

(defun plan-review--render-part (run part)
  "Return display text for an assistant message PART in RUN."
  (let-alist part
    (pcase .type
      ("text" (concat (string-trim .text) "\n"))
      ("tool_use" (propertize (format "  → %s %s\n" .name (plan-review--tool-summary run .input))
                              'face 'font-lock-function-name-face)))))

(defun plan-review--render-event (run event)
  "Update RUN from a stream JSON EVENT and return display text."
  (let-alist event
    (pcase .type
      ("system"
       (when (equal .subtype "init")
         (setf (plan-review-run-session run) .session_id)
         (propertize (format "· session %s · model %s\n" .session_id (or .model "?"))
                     'face 'shadow)))
      ("assistant"
       (mapconcat (lambda (part) (plan-review--render-part run part))
                  (and (listp .message.content) .message.content) ""))
      ("user"
       (mapconcat (lambda (part)
                    (let-alist part
                      (when (and (equal .type "tool_result") .is_error)
                        (propertize (format "  ✗ %s\n" (plan-review--truncate
                                                         (plan-review--tool-result-text .content) 200))
                                    'face 'error))))
                  (and (listp .message.content) .message.content) ""))
      ("result"
       (setf (plan-review-run-result run) .result
             (plan-review-run-is-error run) (and .is_error t)
             (plan-review-run-cost run) .total_cost_usd
             (plan-review-run-duration run) (and .duration_ms (/ .duration_ms 1000.0)))
       (when .session_id
         (setf (plan-review-run-session run) .session_id))
       (propertize (format "\n%s %s · %s turns · %.0fs%s\n"
                           (if .is_error "✗" "✓") (or .subtype "done") (or .num_turns "?")
                           (or (plan-review-run-duration run) 0)
                           (if .total_cost_usd (format " · $%.2f" .total_cost_usd) ""))
                   'face (if .is_error 'error 'success))))))

(defun plan-review--handle-json-line (process run line)
  "Render one stream JSON LINE from PROCESS for RUN."
  (let ((line (string-trim line)))
    (unless (string-empty-p line)
      (let ((event (and (string-prefix-p "{" line)
                        (condition-case nil
                            (json-parse-string line :object-type 'alist :array-type 'list
                                               :null-object nil :false-object nil)
                          (error nil)))))
        (plan-review--append process (if event
                                         (plan-review--render-event run event)
                                       (concat line "\n")))))))

(defun plan-review--filter (process chunk)
  "Handle output CHUNK from agent PROCESS."
  (let ((run (process-get process 'plan-review-run)))
    (push chunk (plan-review-run-raw run))
    (if (not (eq (plan-review-run-format run) 'stream-json))
        (plan-review--append process (ansi-color-apply chunk))
      (let ((lines (split-string (concat (plan-review-run-partial run) chunk) "\n")))
        (setf (plan-review-run-partial run) (car (last lines)))
        (dolist (line (butlast lines))
          (plan-review--handle-json-line process run line))))))

(defun plan-review--format-run (run backend)
  "Return the Runs entry text for RUN on BACKEND."
  (concat
   (format "** %s %s · %s · R%d\n" (plan-review--timestamp) backend
           (plan-review-run-verdict run) (plan-review-run-round run))
   ":PROPERTIES:\n"
   (format ":RUN_ID: %s\n:ROUND: %d\n:VERDICT: %s\n:BACKEND: %s\n:STATUS: running\n:DIR: %s\n"
           (plan-review-run-id run) (plan-review-run-round run) (plan-review-run-verdict run) backend
           (file-relative-name (plan-review-run-dir run)
                               (plan-review-project-root (plan-review-run-project run))))
   ":END:\n"))

(defun plan-review--finish-run-entry (run ok code)
  "Record the outcome of RUN in the current notes buffer.
OK is non-nil on success; CODE is the exit status."
  (goto-char (point-min))
  (when (re-search-forward (format "^[ \t]*:RUN_ID:[ \t]*%s[ \t]*$"
                                   (regexp-quote (plan-review-run-id run)))
                           nil t)
    (re-search-backward "^\\*\\*[ \t]")
    (let ((heading (point)))
      (plan-review--drawer-put heading "STATUS" (if ok "ok" "failed"))
      (plan-review--drawer-put heading "EXIT" (number-to-string code))
      (when (plan-review-run-session run)
        (plan-review--drawer-put heading "SESSION_ID" (plan-review-run-session run)))
      (when (plan-review-run-cost run)
        (plan-review--drawer-put heading "COST_USD" (format "%.4f" (plan-review-run-cost run))))
      (when (plan-review-run-duration run)
        (plan-review--drawer-put heading "DURATION_S" (format "%.0f" (plan-review-run-duration run))))
      (let ((result (plan-review-run-result run)))
        (when (and result (not (string-empty-p (string-trim result))))
          (goto-char heading)
          (end-of-line)
          (goto-char (if (re-search-forward "^\\*+[ \t]" nil t) (match-beginning 0) (point-max)))
          (skip-chars-backward " \t\n")
          (insert "\n#+begin_src markdown\n" (plan-review--escape (string-trim result))
                  "\n#+end_src"))))))

(defun plan-review--write-run-files (process run)
  "Save PROCESS output and RUN data into the run directory."
  (let ((dir (plan-review-run-dir run)))
    (when (file-directory-p dir)
      (let ((coding-system-for-write 'utf-8))
        (when (buffer-live-p (process-buffer process))
          (with-current-buffer (process-buffer process)
            (write-region nil nil (expand-file-name "output.log" dir) nil 'silent)))
        (with-temp-file (expand-file-name "stream.log" dir)
          (apply #'insert (reverse (plan-review-run-raw run))))
        (when (plan-review-run-result run)
          (with-temp-file (expand-file-name "result.md" dir)
            (insert (plan-review-run-result run))))))))

(defun plan-review--notify (title text)
  "Show TITLE and TEXT in the echo area and optionally the desktop."
  (message "%s: %s" title text)
  (when (and plan-review-desktop-notify (executable-find "terminal-notifier"))
    (ignore-errors
      (start-process "plan-review-notify" nil "terminal-notifier"
                     "-title" title "-message" text))))

(defun plan-review--sentinel (process _event)
  "Finish the review when agent PROCESS exits."
  (unless (process-live-p process)
    (let* ((run (process-get process 'plan-review-run))
           (file (plan-review-run-file run))
           (project (plan-review-run-project run))
           (verdict (plan-review-run-verdict run))
           (round (plan-review-run-round run))
           (code (process-exit-status process)))
      (unwind-protect
          (progn
            (when (and (eq (plan-review-run-format run) 'stream-json)
                       (not (string-empty-p (plan-review-run-partial run))))
              (plan-review--handle-json-line process run (plan-review-run-partial run))
              (setf (plan-review-run-partial run) ""))
            (let* ((ok (and (eq (process-status process) 'exit)
                            (zerop code)
                            (not (plan-review-run-is-error run))))
                   (state (if ok (if (eq verdict 'approve) "approved" "revised") "failed")))
              (plan-review--append process
                                   (propertize (format "\nExit %d. Plan state: %s.\n" code state)
                                               'face (if ok 'success 'error)))
              (plan-review--write-run-files process run)
              (when (and ok plan-review-stamp-plans)
                (plan-review--stamp-plan project file verdict round))
              (plan-review--with-sidecar project file
                (plan-review--put "STATE" state)
                (when ok
                  (plan-review--put "RESULT_SHA1" (plan-review--file-sha1 file)))
                (when (plan-review-run-session run)
                  (plan-review--put "SESSION_ID" (plan-review-run-session run)))
                (plan-review--put "UPDATED" (plan-review--timestamp))
                (plan-review--finish-run-entry run ok code))
              (remhash (plan-review--key file) plan-review--runs)
              (plan-review--revert-plan-buffer file)
              (plan-review--after-change file)
              (plan-review--notify
               "Plan review"
               (if ok
                   (format "%s %s. Review it again from the queue." (file-name-nondirectory file) state)
                 (format "%s run failed (exit %d). See %s." (file-name-nondirectory file) code
                         (plan-review--run-buffer-name file))))))
        (remhash (plan-review--key file) plan-review--runs)
        (plan-review--start-pending)))))

(defun plan-review--child-environment ()
  "Return `process-environment' for agent runs."
  (seq-remove (lambda (entry) (string-prefix-p "CLAUDECODE=" entry))
              process-environment))

(defun plan-review--launch (file)
  "Start an agent run for FILE and return its process."
  (let* ((project (plan-review--project-for-file file))
         (review (plan-review--read project file))
         (props (plist-get review :props))
         (round (plan-review--prop-number props "ROUND" 1))
         (verdict (plan-review--verdict props))
         (comments (plan-review--round-comments review round))
         (backend (or (plan-review-project-backend project) plan-review-backend))
         (builder (or (alist-get backend plan-review-backends)
                      (user-error "Unknown backend %s" backend)))
         (name (format "plan-review: %s" (file-name-nondirectory file)))
         (spec (funcall builder (plan-review-project-root project) file name))
         (id (format-time-string "%Y%m%dT%H%M%S"))
         (dir (expand-file-name id (plan-review--runs-path project file)))
         (prompt (plan-review-build-prompt project file verdict round comments))
         (buffer (get-buffer-create (plan-review--run-buffer-name file)))
         (run (plan-review--run-create :file (expand-file-name file) :project project :id id
                                       :dir dir :verdict verdict :round round
                                       :format (plist-get spec :format))))
    (make-directory dir t)
    (copy-file file (expand-file-name (concat "before." (file-name-extension file)) dir) t)
    (with-temp-file (expand-file-name "prompt.md" dir) (insert prompt))
    (with-current-buffer buffer
      (let ((inhibit-read-only t))
        (erase-buffer)
        (plan-review-run-mode)
        (setq plan-review--plan-file (expand-file-name file))
        (insert (propertize (format "%s · %s · round %d · %d note%s · %s\n\n"
                                    (plan-review--rel project file) verdict round (length comments)
                                    (if (= (length comments) 1) "" "s") backend)
                            'face 'bold))))
    (plan-review--with-sidecar project file
      (plan-review--put "STATE" "running")
      (plan-review--put "SUBMITTED_SHA1" (plan-review--file-sha1 file))
      (plan-review--put "UPDATED" (plan-review--timestamp))
      (plan-review--insert-entry "Runs" (plan-review--format-run run backend)))
    (let ((process
           (condition-case err
               (let ((default-directory (plan-review-project-root project))
                     (process-environment (plan-review--child-environment)))
                 (make-process :name name :buffer buffer
                               :command (plist-get spec :command)
                               :connection-type 'pipe :coding 'utf-8
                               :filter #'plan-review--filter
                               :sentinel #'plan-review--sentinel))
             (error
              (plan-review--with-sidecar project file (plan-review--put "STATE" "failed"))
              (signal (car err) (cdr err))))))
      (process-put process 'plan-review-run run)
      (puthash (plan-review--key file) process plan-review--runs)
      (process-send-string process prompt)
      (process-send-eof process)
      (plan-review--after-change file)
      process)))

(defun plan-review--start-pending ()
  "Start queued runs while slots are free."
  (while (and plan-review--pending
              (< (plan-review--live-run-count) plan-review-max-concurrent-runs))
    (let ((file (pop plan-review--pending)))
      (condition-case err
          (plan-review--launch file)
        (error (message "plan-review: could not start %s: %s"
                        (file-name-nondirectory file) (error-message-string err)))))))

(defun plan-review--enqueue (file)
  "Start a run for FILE now, or queue it when all slots are busy."
  (if (< (plan-review--live-run-count) plan-review-max-concurrent-runs)
      (progn
        (plan-review--launch file)
        (message "Submitted %s. %d run%s active. The queue shows it as revised when done."
                 (file-name-nondirectory file) (plan-review--live-run-count)
                 (if (= (plan-review--live-run-count) 1) "" "s")))
    (setq plan-review--pending (append plan-review--pending (list (expand-file-name file))))
    (plan-review--with-sidecar (plan-review--project-for-file file) file
      (plan-review--put "STATE" "queued"))
    (plan-review--after-change file)
    (message "Queued %s behind %d active runs." (file-name-nondirectory file)
             (plan-review--live-run-count))))

(defun plan-review--finish-locally (project file verdict round comments)
  "Finish VERDICT for FILE in PROJECT without an agent.
ROUND and COMMENTS describe the review."
  (when plan-review-stamp-plans
    (plan-review--stamp-plan project file verdict round)
    (when (and (eq verdict 'reject) comments)
      (plan-review--append-rejection file round comments)))
  (plan-review--with-sidecar project file
    (plan-review--put "STATE" (if (eq verdict 'approve) "approved" "rejected"))
    (plan-review--put "RESULT_SHA1" (plan-review--file-sha1 file))
    (plan-review--put "UPDATED" (plan-review--timestamp)))
  (plan-review--revert-plan-buffer file)
  (plan-review--after-change file)
  (message "%s %s in round %d. No agent run needed."
           (file-name-nondirectory file) (if (eq verdict 'approve) "approved" "rejected") round))

(defun plan-review--check-saved (file)
  "Signal an error when FILE's buffer has unsaved edits."
  (when-let ((buffer (find-buffer-visiting file)))
    (when (buffer-modified-p buffer)
      (user-error "Save %s before submitting" (file-name-nondirectory file)))))

;;;###autoload
(defun plan-review-submit (&optional file)
  "Submit the review of FILE (default: the current plan).
Changes, and approve with notes, start an agent run.  Approve with no
notes, and every reject, finish in Emacs."
  (interactive)
  (let* ((file (expand-file-name (or file (plan-review--current-plan-file))))
         (from-plan (and plan-review-mode buffer-file-name
                         (equal (plan-review--key buffer-file-name) (plan-review--key file))))
         (project (plan-review--project-for-file file))
         (review (plan-review--read project file))
         (props (plist-get review :props))
         (round (plan-review--prop-number props "ROUND" 1))
         (verdict (plan-review--verdict props))
         (comments (plan-review--round-comments review round))
         (count (length comments))
         (done nil))
    (unless verdict
      (user-error "No verdict yet: a approve, x changes, X reject"))
    (when (plan-review--active-p file)
      (user-error "%s is already submitted" (file-name-nondirectory file)))
    (when (member (plan-review--prop props "STATE") '("revised" "approved" "rejected"))
      (user-error "Round %d is finished. Add a note or verdict to start round %d"
                  round (1+ round)))
    (plan-review--check-saved file)
    (cond
     ((eq verdict 'reject)
      (plan-review--finish-locally project file verdict round comments)
      (setq done t))
     ((and (eq verdict 'approve) (zerop count))
      (plan-review--finish-locally project file verdict round nil)
      (setq done t))
     ((zerop count)
      (user-error "Verdict is changes, but round %d has no notes. Press c to add one" round))
     ((or (not plan-review-confirm-submit)
          (y-or-n-p (format "Send %d note%s on %s to %s (%s)? "
                            count (if (= count 1) "" "s") (file-name-nondirectory file)
                            (or (plan-review-project-backend project) plan-review-backend)
                            verdict)))
      (plan-review--enqueue file)
      (setq done t)))
    (when (and done from-plan plan-review-advance-after-submit)
      (plan-review-next))))

;;;; Commands: navigation and inspection

;;;###autoload
(defun plan-review-start (file)
  "Open FILE for review.
Interactively, review the current file, or prompt with a prefix
argument or when the current buffer is not a plan."
  (interactive
   (list (if (and (not current-prefix-arg) buffer-file-name
                  (string-match-p plan-review-file-regexp buffer-file-name)
                  (not (plan-review--plan-from-sidecar buffer-file-name)))
             buffer-file-name
           (read-file-name "Review plan: " nil nil t))))
  (let* ((file (expand-file-name file))
         (existing (find-buffer-visiting file))
         (previous (current-buffer))
         (drop-previous (and plan-review-mode plan-review--opened-by-us
                             (not (buffer-modified-p)))))
    (find-file file)
    (unless existing
      (setq plan-review--opened-by-us t))
    (if plan-review-mode
        (plan-review-refresh)
      (plan-review-mode 1))
    (when (and drop-previous (buffer-live-p previous) (not (eq previous (current-buffer))))
      (kill-buffer previous))
    (message "Reviewing %s. c note, a/x/X verdict, S submit, J next, ? menu."
             (file-name-nondirectory file))))

(defun plan-review--rows ()
  "Return queue rows for the selected projects, sorted."
  (let (rows)
    (dolist (project (plan-review--registered-projects))
      (when (or (null plan-review--queue-project)
                (equal plan-review--queue-project (plan-review-project-name project)))
        (dolist (file (plan-review--project-plans project))
          (push (plan-review--row project file) rows))))
    (sort rows #'plan-review--row<)))

(defun plan-review--row (project file)
  "Return the queue row for FILE in PROJECT."
  (let* ((info (plan-review--plan-info file))
         (review (plan-review--read project file))
         (props (plist-get review :props))
         (round (plan-review--prop-number props "ROUND" 1)))
    (list :file file :project project :info info
          :status (plan-review--status file props)
          :round round
          :verdict (plan-review--verdict props)
          :notes (length (plan-review--round-comments review round))
          :changed (plan-review--changed-p props info))))

(defun plan-review--row< (a b)
  "Return non-nil when row A sorts before row B."
  (let ((rank-a (nth 1 (assq (plist-get a :status) plan-review-states)))
        (rank-b (nth 1 (assq (plist-get b :status) plan-review-states))))
    (if (/= rank-a rank-b)
        (< rank-a rank-b)
      (time-less-p (plist-get (plist-get b :info) :mtime)
                   (plist-get (plist-get a :info) :mtime)))))

;;;###autoload
(defun plan-review-next ()
  "Open the next plan that needs review."
  (interactive)
  (let* ((current (and plan-review-mode buffer-file-name))
         (current-key (and current (plan-review--key current)))
         (target (seq-find (lambda (row)
                             (and (memq (plist-get row :status) plan-review--actionable)
                                  (not (equal (plan-review--key (plist-get row :file)) current-key))))
                           (plan-review--rows))))
    (if target
        (plan-review-start (plist-get target :file))
      (message "No plans left to review.")
      (plan-review-queue))))

(defun plan-review-quit ()
  "Stop reviewing the current plan and show the queue."
  (interactive)
  (when plan-review-mode
    (let ((drop (and plan-review--opened-by-us (not (buffer-modified-p))))
          (buffer (current-buffer)))
      (plan-review-mode -1)
      (when drop (kill-buffer buffer))))
  (plan-review-queue))

(defun plan-review-edit ()
  "Make the plan editable.  \\[plan-review-start] resumes the review."
  (interactive)
  (plan-review-mode -1)
  (setq buffer-read-only nil)
  (message "Editing. Save, then SPC o r r (M-x plan-review-start) to resume the review."))

(defun plan-review-show-notes ()
  "Toggle the notes file for the current plan in a side window."
  (interactive)
  (let* ((file (plan-review--current-plan-file))
         (buffer (plan-review--sidecar-buffer (plan-review--project-for-file file) file))
         (window (get-buffer-window buffer)))
    (if (and window (not (eq window (selected-window))))
        (delete-window window)
      (display-buffer buffer '((display-buffer-in-side-window)
                               (side . right) (slot . 0) (window-width . 0.4))))))

(defun plan-review--latest-run-dir (file)
  "Return the newest run directory for FILE, or nil."
  (let ((runs (plan-review--runs-path (plan-review--project-for-file file) file)))
    (when (file-directory-p runs)
      (car (last (directory-files runs t "\\`[0-9]\\{8\\}T[0-9]\\{6\\}\\'"))))))

(defun plan-review-diff (&optional use-ediff)
  "Show what the last agent run changed in the current plan.
With prefix argument USE-EDIFF, use Ediff."
  (interactive "P")
  (let* ((file (plan-review--current-plan-file))
         (dir (or (plan-review--latest-run-dir file)
                  (user-error "No agent run recorded for %s" (file-name-nondirectory file))))
         (before (car (directory-files dir t "\\`before\\."))))
    (if use-ediff
        (ediff-files before file)
      (diff before file nil 'noasync))))

(defun plan-review-show-log ()
  "Show the output of the current plan's latest agent run."
  (interactive)
  (let* ((file (plan-review--current-plan-file))
         (buffer (get-buffer (plan-review--run-buffer-name file)))
         (dir (plan-review--latest-run-dir file)))
    (cond
     ((buffer-live-p buffer) (display-buffer buffer))
     (dir (find-file-other-window (expand-file-name "output.log" dir)))
     (t (user-error "No agent run recorded for %s" (file-name-nondirectory file))))))

(defun plan-review-kill-run ()
  "Stop the agent run for the current plan."
  (interactive)
  (let* ((file (plan-review--current-plan-file))
         (process (gethash (plan-review--key file) plan-review--runs)))
    (if (and process (process-live-p process))
        (progn (interrupt-process process) (message "Stopping run for %s." (file-name-nondirectory file)))
      (user-error "No live run for %s" (file-name-nondirectory file)))))

(defun plan-review-resume-session ()
  "Continue the last Claude session for the current plan in a terminal."
  (interactive)
  (let* ((file (plan-review--current-plan-file))
         (project (plan-review--project-for-file file))
         (session (or (plan-review--prop (plist-get (plan-review--read project file) :props)
                                         "SESSION_ID")
                      (user-error "No session recorded for %s" (file-name-nondirectory file))))
         (root (plan-review-project-root project))
         (command (format "claude --resume %s" session)))
    (kill-new (format "cd %s && %s" (shell-quote-argument root) command))
    (if (fboundp 'vterm)
        (let ((default-directory root))
          (vterm (format "*claude %s*" (file-name-nondirectory file)))
          (vterm-send-string command)
          (vterm-send-return))
      (message "Copied: cd %s && %s" root command))))

;;;; Queue

(defvar-local plan-review--queue-all-rows nil
  "Rows before filtering, for header counts.")

(defvar plan-review-queue-mode-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map tabulated-list-mode-map)
    (define-key map (kbd "RET") #'plan-review-queue-open)
    (define-key map "a" #'plan-review-approve)
    (define-key map "x" #'plan-review-request-changes)
    (define-key map "X" #'plan-review-reject)
    (define-key map "C" #'plan-review-comment-general)
    (define-key map "D" #'plan-review-defer)
    (define-key map "S" #'plan-review-submit)
    (define-key map "J" #'plan-review-next)
    (define-key map "d" #'plan-review-diff)
    (define-key map "L" #'plan-review-show-log)
    (define-key map "o" #'plan-review-show-notes)
    (define-key map "R" #'plan-review-resume-session)
    (define-key map "f" #'plan-review-queue-cycle-filter)
    (define-key map "P" #'plan-review-queue-set-project)
    (define-key map "r" #'revert-buffer)
    (define-key map "?" #'plan-review-dispatch)
    map)
  "Keymap for `plan-review-queue-mode'.")

(defun plan-review--age (time)
  "Return a short age string for TIME."
  (let ((seconds (float-time (time-subtract nil time))))
    (cond ((< seconds 3600) (format "%dm" (max 1 (floor seconds 60))))
          ((< seconds 86400) (format "%dh" (floor seconds 3600)))
          ((< seconds (* 14 86400)) (format "%dd" (floor seconds 86400)))
          (t (format "%dw" (floor seconds (* 7 86400)))))))

(defun plan-review--row-entry (row)
  "Return a `tabulated-list-entries' element for ROW."
  (let* ((info (plist-get row :info))
         (status (plist-get row :status))
         (file (plist-get row :file))
         (project (plist-get row :project))
         (notes (plist-get row :notes)))
    (list file
          (vector
           (propertize (concat (symbol-name status) (if (plist-get row :changed) "*" ""))
                       'face (plan-review--state-face status)
                       'help-echo (concat (nth 3 (assq status plan-review-states))
                                          (when (plist-get row :changed)
                                            "; * = file changed since the last review")))
           (if (plist-get row :verdict) (symbol-name (plist-get row :verdict)) "")
           (plan-review-project-name project)
           (plan-review--age (plist-get info :mtime))
           (number-to-string (plist-get info :lines))
           (if (> notes 0) (number-to-string notes) "")
           (propertize (file-name-nondirectory file)
                       'help-echo (plan-review--rel project file))
           (or (plist-get info :title) "")))))

(defun plan-review--queue-header ()
  "Return the queue header line."
  (let* ((rows plan-review--queue-all-rows)
         (count (lambda (&rest states)
                  (seq-count (lambda (row) (memq (plist-get row :status) states)) rows)))
         (finished (funcall count 'revised 'approved 'rejected 'running 'queued 'deferred)))
    (concat
     (propertize (format " %d/%d reviewed" finished (length rows)) 'face 'success)
     (format "  │ revised %d  draft %d  new %d  running %d"
             (funcall count 'revised) (funcall count 'draft) (funcall count 'new)
             (funcall count 'running 'queued))
     (format "  │ filter %s · %s" plan-review-queue-filter (or plan-review--queue-project "all projects"))
     (propertize "  │ RET review  J next  S submit  f filter  P project  ? menu" 'face 'shadow))))

(defun plan-review--queue-refresh ()
  "Recompute the queue entries."
  (let* ((rows (plan-review--rows))
         (states (cdr (assq plan-review-queue-filter plan-review--filters))))
    (setq plan-review--queue-all-rows rows)
    (setq tabulated-list-entries
          (mapcar #'plan-review--row-entry
                  (if states
                      (seq-filter (lambda (row) (memq (plist-get row :status) states)) rows)
                    rows)))
    (setq header-line-format (plan-review--queue-header))))

(define-derived-mode plan-review-queue-mode tabulated-list-mode "Plan-Review"
  "List planning documents to review.
\\{plan-review-queue-mode-map}"
  (setq tabulated-list-format
        [("State" 12 t) ("Verdict" 8 t) ("Project" 18 t) ("Age" 4 nil :right-align t)
         ("Lines" 5 nil :right-align t) ("Notes" 5 nil :right-align t) ("File" 46 t) ("Title" 0 t)]
        tabulated-list-padding 1
        tabulated-list-sort-key nil
        tabulated-list-use-header-line nil)
  (add-hook 'tabulated-list-revert-hook #'plan-review--queue-refresh nil t)
  (tabulated-list-init-header))

(defun plan-review--refresh-queue ()
  "Refresh the queue buffer when it exists."
  (when-let ((buffer (get-buffer plan-review-queue-buffer-name)))
    (when (get-buffer-window buffer t)
      (with-current-buffer buffer
        (when (derived-mode-p 'plan-review-queue-mode)
          (plan-review--queue-refresh)
          (tabulated-list-print t))))))

;;;###autoload
(defun plan-review-queue ()
  "Show planning documents to review."
  (interactive)
  (let ((buffer (get-buffer-create plan-review-queue-buffer-name)))
    (with-current-buffer buffer
      (unless (derived-mode-p 'plan-review-queue-mode)
        (plan-review-queue-mode))
      (plan-review--queue-refresh)
      (tabulated-list-print t))
    (pop-to-buffer-same-window buffer)))

(defun plan-review-queue-open ()
  "Review the plan on the current queue line."
  (interactive)
  (plan-review-start (or (tabulated-list-get-id) (user-error "No plan on this line"))))

(defun plan-review-queue-cycle-filter ()
  "Cycle the queue filter: active, done, all."
  (interactive)
  (let ((names (mapcar #'car plan-review--filters)))
    (setq plan-review-queue-filter
          (or (cadr (memq plan-review-queue-filter names)) (car names))))
  (revert-buffer)
  (message "Queue filter: %s" plan-review-queue-filter))

(defun plan-review-queue-set-project (name)
  "Limit the queue to project NAME.  Empty input shows all projects."
  (interactive
   (list (completing-read "Project (empty for all): "
                          (mapcar #'car plan-review-projects) nil t)))
  (setq plan-review--queue-project (if (string-empty-p name) nil name))
  (revert-buffer))

;;;; Menu

;;;###autoload (autoload 'plan-review-dispatch "plan-review" nil t)
(transient-define-prefix plan-review-dispatch ()
  "Plan review commands."
  [["Notes"
    ("c" "note on line/region" plan-review-comment)
    ("C" "general note" plan-review-comment-general)
    ("o" "notes file" plan-review-show-notes)]
   ["Verdict"
    ("a" "approve" plan-review-approve)
    ("x" "request changes" plan-review-request-changes)
    ("X" "reject" plan-review-reject)
    ("D" "defer, open next" plan-review-defer)]
   ["Agent"
    ("S" "submit" plan-review-submit)
    ("d" "diff last run" plan-review-diff)
    ("l" "run output" plan-review-show-log)
    ("k" "stop run" plan-review-kill-run)
    ("r" "resume Claude session" plan-review-resume-session)]
   ["Go"
    ("J" "next plan" plan-review-next)
    ("q" "queue" plan-review-queue)
    ("i" "edit plan" plan-review-edit)]])

;;;; Evil

(with-eval-after-load 'evil
  (pcase-dolist (`(,key . ,command) plan-review--review-bindings)
    (evil-define-minor-mode-key '(normal motion) 'plan-review-mode
      (kbd key) (plan-review--read-only-binding command)))
  (evil-define-minor-mode-key 'visual 'plan-review-mode
    "c" (plan-review--read-only-binding #'plan-review-comment))
  (evil-set-initial-state 'plan-review-queue-mode 'emacs)
  (evil-set-initial-state 'plan-review-run-mode 'motion))

(provide 'plan-review)
;;; plan-review.el ends here
