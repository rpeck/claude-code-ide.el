;;; claude-code-ide-transcript-tests.el --- Tests for the transcript readers and the handover document  -*- lexical-binding: t; -*-

;; This file is not part of GNU Emacs.

;;; Commentary:

;; Tests for claude-code-ide-transcript.el: the CC and Codex readers,
;; the workspace state from Git, and the handover document.  The
;; transcripts in tests/fixtures/transcripts/ are synthetic, and all
;; their text starts with cci-test.  Git repositories are made in
;; temporary folders, with the global and system Git configuration
;; turned off.  claude-code-ide-tests.el loads this file.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'json)
(require 'claude-code-ide-transcript)

(defconst claude-code-ide-transcript-tests--fixtures
  (expand-file-name "fixtures/transcripts/"
                    (file-name-directory (or load-file-name buffer-file-name)))
  "Folder of the synthetic transcripts.")

(defconst claude-code-ide-transcript-tests--root "/tmp/cci-test-proj"
  "Working folder that the fixtures name.  It is not created.")

(defun claude-code-ide-transcript-tests--fixture (name)
  "Return the file of the fixture NAME."
  (expand-file-name name claude-code-ide-transcript-tests--fixtures))

(defconst claude-code-ide-transcript-tests--git-environment
  '("GIT_CONFIG_NOSYSTEM=1" "GIT_CONFIG_GLOBAL=/dev/null"
    "GIT_AUTHOR_NAME=cci-test" "GIT_AUTHOR_EMAIL=cci-test@example.invalid"
    "GIT_COMMITTER_NAME=cci-test" "GIT_COMMITTER_EMAIL=cci-test@example.invalid")
  "Environment for Git in the tests: no user configuration.")

(defun claude-code-ide-transcript-tests--git (dir &rest args)
  "Run git ARGS in DIR and return its trimmed output.  Signal an error on failure."
  (with-temp-buffer
    (let ((default-directory (file-name-as-directory dir)))
      (unless (eq 0 (apply #'call-process "git" nil t nil args))
        (error "Command git %S failed: %s" args (buffer-string))))
    (string-trim (buffer-string))))

(defun claude-code-ide-transcript-tests--write (file text)
  "Write TEXT to FILE, and make its folder."
  (make-directory (file-name-directory file) t)
  (with-temp-file file (insert text)))

(defun claude-code-ide-transcript-tests--commit (dir file text message &optional date)
  "Write TEXT to FILE in DIR and commit it with MESSAGE, at DATE when given."
  (claude-code-ide-transcript-tests--write (expand-file-name file dir) text)
  (claude-code-ide-transcript-tests--git dir "add" file)
  (let ((process-environment
         (append (and date (list (concat "GIT_AUTHOR_DATE=" date)
                                 (concat "GIT_COMMITTER_DATE=" date)))
                 process-environment)))
    (claude-code-ide-transcript-tests--git dir "commit" "-q" "-m" message)))

(defmacro claude-code-ide-transcript-tests--with-dir (var &rest body)
  "Run BODY with VAR bound to a new temporary folder, and remove it after.
Git in BODY uses no user configuration.  HOME is the folder, and
CODEX_HOME is the folder codex-home in it, so BODY never reads the
real configuration of Claude Code or Codex."
  (declare (indent 1))
  `(let* ((,var (file-name-as-directory (make-temp-file "cci-test-transcript-" t)))
          (process-environment
           (append claude-code-ide-transcript-tests--git-environment
                   (list (concat "HOME=" (directory-file-name ,var))
                         (concat "CODEX_HOME=" ,var "codex-home")
                         ;; An entry without "=" removes the variable.
                         "CLAUDE_CONFIG_DIR")
                   process-environment)))
     (unwind-protect
         (progn ,@body)
       (delete-directory ,var t))))

(defmacro claude-code-ide-transcript-tests--with-repo (var &rest body)
  "Run BODY with VAR bound to a new Git repository on branch cci-test-branch."
  (declare (indent 1))
  `(claude-code-ide-transcript-tests--with-dir ,var
     (claude-code-ide-transcript-tests--git ,var "init" "-q" "-b" "cci-test-branch")
     ,@body))

(defun claude-code-ide-transcript-tests--count (needle haystack)
  "Return how many times the string NEEDLE is in HAYSTACK."
  (let ((count 0) (start 0))
    (while (string-match (regexp-quote needle) haystack start)
      (setq count (1+ count) start (match-end 0)))
    count))

(defun claude-code-ide-transcript-tests--before-p (first second text)
  "Return non-nil when FIRST is in TEXT before SECOND."
  (let ((a (string-search first text)) (b (string-search second text)))
    (and a b (< a b))))

;;; Readers

(ert-deftest claude-code-ide-test-transcript-read-claude ()
  "The CC reader returns the turns of people and the assistant, and skips the rest.
Thinking, meta records, CLI output, subagent records, tool results, a
broken line and an unknown record type do not give turns."
  (should
   (equal
    (claude-code-ide-transcript-read-claude
     (claude-code-ide-transcript-tests--fixture "claude-leg1.jsonl")
     claude-code-ide-transcript-tests--root)
    '((:role user :text "cci-test-chain: add mean_of and fmt_report to stats.py."
             :tools nil :time "2026-11-17T10:01:00.000Z")
      (:role assistant
             :text "cci-test: I look at the project first.\n\ncci-test: Done. mean_of and fmt_report are in stats.py."
             :tools ("Bash: git status" "Edit: stats.py")
             :time "2026-11-17T10:04:00.000Z")
      (:role user :text "/model cci-test-model" :tools nil :time "2026-11-17T10:11:00.000Z")
      (:role user :text "cci-test-chain: also add clamp to util.py.\n[image]"
             :tools nil :time "2026-11-17T10:13:00.000Z")
      (:role assistant :text "cci-test: clamp is in util.py." :tools ("Write: util.py")
             :time "2026-11-17T10:15:00.000Z")))))

(ert-deftest claude-code-ide-test-transcript-read-codex ()
  "The Codex reader uses the item_completed events and skips reasoning.
Response items, a broken line, an unknown record type and an unknown
item type do not give turns."
  (let ((turns (claude-code-ide-transcript-read-codex
                (claude-code-ide-transcript-tests--fixture "codex-leg2.jsonl")
                claude-code-ide-transcript-tests--root)))
    (should (= (length turns) 4))
    (should (claude-code-ide-transcript-document-id (plist-get (nth 0 turns) :text)))
    (should (equal (cddr (nth 1 turns))
                   '(:text "ready cci-test-bootstrap-h1"
                           :tools ("apply_patch: add .handover/cci-test-h1-state.md")
                           :time "2026-11-17T11:05:00.000Z")))
    (should (equal (nth 2 turns)
                   '(:role user
                           :text "cci-test-chain: rename fmt_report to format_summary with JSON output."
                           :tools nil :time "2026-11-17T11:10:00.000Z")))
    (should (equal (nth 3 turns)
                   '(:role assistant
                           :text "cci-test: I change stats.py.\n\ncci-test: format_summary returns JSON now."
                           :tools ("exec: python3 -m pytest -q (exit 1)"
                                   "apply_patch: update stats.py"
                                   "mcp: emacs-tools/getDiagnostics")
                           :time "2026-11-17T11:11:00.000Z")))
    (should-not (cl-some (lambda (turn)
                           (string-match-p "reasoning\\|response-item\\|unknown\\|broken"
                                           (or (plist-get turn :text) "")))
                         turns))))

(ert-deftest claude-code-ide-test-transcript-read-codex-legacy ()
  "An imported rollout without item_completed events gives its turns from the events.
A tool call of the import becomes a tool line; its result is left out."
  (should
   (equal (claude-code-ide-transcript-read-codex
           (claude-code-ide-transcript-tests--fixture "codex-legacy.jsonl")
           claude-code-ide-transcript-tests--root)
          '((:role user :text "cci-test-import: read README.md" :tools nil
                   :time "2026-11-17T11:01:00.000Z")
            (:role assistant :text "cci-test: The README names the project."
                   :tools ("Read: file: README.md")
                   :time "2026-11-17T11:03:00.000Z")))))

(ert-deftest claude-code-ide-test-transcript-reader-forms ()
  "A reader gives (:turns :meta :end-record), or only the turns, as a reader of another package."
  (claude-code-ide-transcript-tests--with-dir dir
    (let* ((file (concat dir "cci-test.jsonl"))
           (turns '((:role user :text "cci-test prompt" :tools nil :time nil)))
           (claude-code-ide-transcript-readers
            `((cci-test-full . ,(lambda (_file _root)
                                  (list :turns turns :meta '(:id "cci-test-id") :end-record 7)))
              (cci-test-turns . ,(lambda (_file _root) turns)))))
      (write-region "" nil file)
      (should (equal (claude-code-ide-transcript--leg-read
                      (list :transcript file :provider 'cci-test-full) dir)
                     (list :format 'cci-test-full :turns turns :meta '(:id "cci-test-id") :end-record 7)))
      (should (equal (claude-code-ide-transcript--leg-read
                      (list :transcript file :provider 'cci-test-turns) dir)
                     (list :format 'cci-test-turns :turns turns :meta nil :end-record nil)))
      (should (equal (claude-code-ide-transcript-read file 'cci-test-full) turns))
      (should (equal (claude-code-ide-transcript-read file 'cci-test-turns) turns)))))

(ert-deftest claude-code-ide-test-transcript-readers-after-reload ()
  "A reader list kept by a reload gets the full readers; other entries stay."
  (let ((other (lambda (_file _root) nil)))
    (should (equal (claude-code-ide-transcript--upgrade-readers
                    `((claude . claude-code-ide-transcript-read-claude)
                      (codex . claude-code-ide-transcript-read-codex)
                      (cci-test . ,other)))
                   `((claude . claude-code-ide-transcript--read-claude-full)
                     (codex . claude-code-ide-transcript--read-codex-full)
                     (cci-test . ,other))))))

(ert-deftest claude-code-ide-test-transcript-format-and-read ()
  "The format comes from the file, and `claude-code-ide-transcript-read' uses it."
  (should (eq (claude-code-ide-transcript-format
               (claude-code-ide-transcript-tests--fixture "claude-leg1.jsonl"))
              'claude))
  (should (eq (claude-code-ide-transcript-format
               (claude-code-ide-transcript-tests--fixture "codex-leg2.jsonl"))
              'codex))
  (should (= (length (claude-code-ide-transcript-read
                      (claude-code-ide-transcript-tests--fixture "codex-legacy.jsonl")))
             2))
  (should-not (claude-code-ide-transcript-read "/nonexistent/cci-test.jsonl"))
  (should-not (claude-code-ide-transcript-read nil))
  (claude-code-ide-transcript-tests--with-dir dir
    (let ((file (expand-file-name "cci-test-other.jsonl" dir)))
      (claude-code-ide-transcript-tests--write file "{\"cci-test\": 1}\nnot json\n")
      (should-not (claude-code-ide-transcript-format file))
      (should-not (claude-code-ide-transcript-read file)))))

(ert-deftest claude-code-ide-test-transcript-broken-first-lines ()
  "Broken lines, empty lines and non-object lines at the start do not stop a read."
  (claude-code-ide-transcript-tests--with-dir dir
    (let ((file (expand-file-name "cci-test-broken.jsonl" dir)))
      (claude-code-ide-transcript-tests--write
       file
       (concat "{\"type\":\"user\",\"message\":\n"
               "\n"
               "[\"type\",\"user\"]\n"
               "{\"type\":\"user\",\"sessionId\":\"cci-test\",\"timestamp\":\"2026-11-17T10:00:00Z\","
               "\"message\":{\"role\":\"user\",\"content\":\"cci-test-after-broken\"}}"))
      (should (equal (claude-code-ide-transcript-read file)
                     '((:role user :text "cci-test-after-broken" :tools nil
                              :time "2026-11-17T10:00:00Z")))))))

(ert-deftest claude-code-ide-test-transcript-claude-prompts ()
  "CC user texts become prompts only when a person wrote them."
  (should (equal (claude-code-ide-transcript--claude-clean-prompt
                  "<command-message>cci-test</command-message>\n<command-name>/cci-test</command-name>\n<command-args></command-args>")
                 "/cci-test"))
  (should (equal (claude-code-ide-transcript--claude-clean-prompt
                  "<bash-input>ls cci-test</bash-input>")
                 "! ls cci-test"))
  (should-not (claude-code-ide-transcript--claude-clean-prompt
               "<bash-stdout>cci-test</bash-stdout><bash-stderr></bash-stderr>"))
  (should-not (claude-code-ide-transcript--claude-clean-prompt
               "<system-reminder>cci-test</system-reminder>"))
  (should-not (claude-code-ide-transcript--claude-clean-prompt "  "))
  (should (equal (claude-code-ide-transcript--claude-clean-prompt "  cci-test <b>x</b> ")
                 "cci-test <b>x</b>"))
  (should-not (claude-code-ide-transcript--claude-prompt
               '((type . "user") (isCompactSummary . t)
                 (message (role . "user") (content . "cci-test summary"))))))

(ert-deftest claude-code-ide-test-transcript-tool-lines ()
  "Tool lines are one line, relative to the root, without a leading cd."
  (let ((claude-code-ide-transcript-tool-line-limit 40))
    (should (equal (claude-code-ide-transcript--command
                    "cd '/tmp/cci-test-proj' && grep -r x /tmp/cci-test-proj/src"
                    "/tmp/cci-test-proj")
                   "grep -r x src"))
    (should (equal (claude-code-ide-transcript--command "ls /tmp/cci-test-proj" "/tmp/cci-test-proj")
                   "ls ."))
    (should (equal (claude-code-ide-transcript--command "ls /tmp/cci-test-proj2" "/tmp/cci-test-proj")
                   "ls /tmp/cci-test-proj2"))
    (should (equal (claude-code-ide-transcript--tool-line "Bash" "echo cci-test\necho two")
                   "Bash: echo cci-test echo two"))
    (should (equal (length (claude-code-ide-transcript--tool-line "Bash" (make-string 100 ?x)))
                   40))
    (should (equal (claude-code-ide-transcript--claude-tool
                    '((name . "Grep") (input (pattern . "cci-test") (path . "/tmp/cci-test-proj/lib")))
                    "/tmp/cci-test-proj")
                   "Grep: cci-test in lib"))
    (should (equal (claude-code-ide-transcript--claude-tool
                    '((name . "mcp__cci_test__tool") (input (count . 3) (query . "cci-test q")))
                    nil)
                   "mcp__cci_test__tool: cci-test q"))))

(ert-deftest claude-code-ide-test-transcript-codex-meta ()
  "The Codex session metadata gives the ID, the folder, the Git commit and the source."
  (should (equal (claude-code-ide-transcript-codex-meta
                  (claude-code-ide-transcript-tests--fixture "codex-leg2.jsonl"))
                 '(:id "cci-test-codex-0002" :cwd "/tmp/cci-test-proj"
                       :commit "0123456789abcdef0123456789abcdef01234567"
                       :branch "cci-test-branch" :time "2026-11-17T11:00:00.000Z"
                       :source "exec")))
  (should-not (claude-code-ide-transcript-codex-meta
               (claude-code-ide-transcript-tests--fixture "claude-leg1.jsonl"))))

;;; Workspace state

(ert-deftest claude-code-ide-test-transcript-workspace-state ()
  "The workspace state has the branch, HEAD, status, diff stat, untracked files and log."
  (claude-code-ide-transcript-tests--with-repo dir
    (claude-code-ide-transcript-tests--commit dir "a.txt" "cci-test a\n" "cci-test first")
    (let ((first (claude-code-ide-transcript-tests--git dir "rev-parse" "HEAD")))
      (claude-code-ide-transcript-tests--commit dir "b.txt" "cci-test b\n" "cci-test second")
      (claude-code-ide-transcript-tests--write (expand-file-name "a.txt" dir) "cci-test a2\n")
      (claude-code-ide-transcript-tests--write (expand-file-name "new/c.txt" dir) "cci-test c\n")
      (let ((state (claude-code-ide-transcript-workspace-state dir first)))
        (should (plist-get state :git))
        (should (equal (plist-get state :branch) "cci-test-branch"))
        (should (equal (plist-get state :head)
                       (claude-code-ide-transcript-tests--git dir "rev-parse" "HEAD")))
        (should (equal (plist-get state :head-subject) "cci-test second"))
        (should (equal (plist-get state :status) '(" M a.txt" "?? new/")))
        (should (equal (plist-get state :since) first))
        (should (= (length (plist-get state :diff-stat)) 3))
        (should (string-match-p "a.txt" (nth 0 (plist-get state :diff-stat))))
        (should (string-match-p "b.txt" (nth 1 (plist-get state :diff-stat))))
        (should (equal (plist-get state :untracked) '("new/c.txt")))
        (should (= (length (plist-get state :log)) 2))
        (should (string-match-p "cci-test second" (car (plist-get state :log)))))
      ;; A SINCE that is not a commit gives no diff stat.
      (let ((state (claude-code-ide-transcript-workspace-state dir "cci-test-no-such-commit")))
        (should-not (plist-get state :since))
        (should-not (plist-get state :diff-stat))))))

(ert-deftest claude-code-ide-test-transcript-workspace-state-edge-cases ()
  "A folder outside Git, a repository without commits and a detached HEAD."
  (claude-code-ide-transcript-tests--with-dir dir
    (should (equal (claude-code-ide-transcript-workspace-state dir)
                   (list :worktree dir :git nil))))
  (should-not (plist-get (claude-code-ide-transcript-workspace-state nil) :git))
  (claude-code-ide-transcript-tests--with-repo dir
    (let ((state (claude-code-ide-transcript-workspace-state dir)))
      (should (plist-get state :git))
      (should (eq (plist-get state :head) 'unknown))
      (should (eq (plist-get state :head-subject) 'unknown))
      (should-not (plist-get state :log)))
    (claude-code-ide-transcript-tests--commit dir "a.txt" "cci-test\n" "cci-test one")
    (claude-code-ide-transcript-tests--git dir "checkout" "-q" "--detach")
    (should (eq (plist-get (claude-code-ide-transcript-workspace-state dir) :branch) 'detached))))

(ert-deftest claude-code-ide-test-transcript-git-line-limit ()
  "A long Git listing is cut, and the last line counts the lines left out."
  (let ((claude-code-ide-transcript-git-line-limit 2))
    (should (equal (claude-code-ide-transcript--lines "a\nb\nc\nd")
                   '("a" "b" "... (2 more lines)")))
    (should (equal (claude-code-ide-transcript--lines "a\n\nb") '("a" "b")))
    (should-not (claude-code-ide-transcript--lines nil))))

(ert-deftest claude-code-ide-test-transcript-commit-at ()
  "The start commit is the last commit before a time stamp."
  (claude-code-ide-transcript-tests--with-repo dir
    (claude-code-ide-transcript-tests--commit dir "a.txt" "1\n" "cci-test one"
                                              "2026-01-01T00:00:00Z")
    (let ((one (claude-code-ide-transcript-tests--git dir "rev-parse" "HEAD")))
      (claude-code-ide-transcript-tests--commit dir "a.txt" "2\n" "cci-test two"
                                                "2026-06-01T00:00:00Z")
      (should (equal (claude-code-ide-transcript-commit-at dir "2026-03-01T00:00:00.000Z") one))
      (should (equal (claude-code-ide-transcript-commit-at dir "2026-07-01T00:00:00Z")
                     (claude-code-ide-transcript-tests--git dir "rev-parse" "HEAD")))
      (should-not (claude-code-ide-transcript-commit-at dir "2025-01-01T00:00:00Z"))
      (should-not (claude-code-ide-transcript-commit-at dir "cci-test not a time")))))

;;; The handover document

(defun claude-code-ide-transcript-tests--stub-provider (file)
  "Return a stub `claude' provider whose transcript is FILE."
  (claude-code-ide-provider-create
   :name 'claude :display-name "cci-test stub" :buffer-name-prefix "cci-test"
   :transcript (lambda (_instance what) (if (eq what 'file) file 'unknown))))

(defun claude-code-ide-transcript-tests--chain-document (dir &rest args)
  "Return the document of the three-leg chain in the repository DIR.
The legs are CC, Codex and CC.  The source is an instance of the
third leg.  ARGS are more keyword arguments; they replace the
arguments of this function."
  (let* ((claude-code-ide-provider--registry nil)
         (source (claude-code-ide-instance-create
                  :id "cci-test-instance-3" :provider 'claude
                  :native-id "cci-test-0000-0000-0000-000000000003"
                  :project-root dir :worktree dir)))
    (claude-code-ide-register-provider
     (claude-code-ide-transcript-tests--stub-provider
      (claude-code-ide-transcript-tests--fixture "claude-leg3.jsonl")))
    ;; ARGS come first: for a key that is given twice, the first value counts.
    (apply #'claude-code-ide-transcript-handover-document
           (append
            args
            (list
             :source source
             :chain (list (list :provider 'claude :instance-id "cci-test-instance-1"
                                :native-id "cci-test-0000-0000-0000-000000000001"
                                :transcript (claude-code-ide-transcript-tests--fixture
                                             "claude-leg1.jsonl"))
                          (list :provider 'codex :instance-id "cci-test-instance-2"
                                :native-id "cci-test-codex-0002"
                                :transcript (claude-code-ide-transcript-tests--fixture
                                             "codex-leg2.jsonl")
                                :handover-id "cci-test-h1" :document-hash "cci-test-hash-h1")
                          ;; The record of the source leg: it gives the handover
                          ;; that started the source.
                          (list :provider 'claude :native-id "cci-test-0000-0000-0000-000000000003"
                                :handover-id "cci-test-h2" :document-hash "cci-test-hash-h2"))
             :context "cci-test-context: the coordinator wants format_summary kept."
             :handover-id "cci-test-h3"
             :target-provider 'codex
             :time 0)))))

(ert-deftest claude-code-ide-test-transcript-handover-chain ()
  "A chain of three legs (CC, Codex, CC) gives one document without nesting.
The original first prompt is in it one time, every user prompt is in it
in order, the state summary of the source is in it, and the earlier
documents and the bootstrap turns are not."
  (claude-code-ide-transcript-tests--with-repo dir
    (claude-code-ide-transcript-tests--commit dir "stats.py" "cci-test\n" "cci-test stats")
    (claude-code-ide-transcript-tests--write
     (expand-file-name ".handover/cci-test-h2-state.md" dir)
     "cci-test-summary-h2: format_summary returns JSON; clamp is reverted.\n")
    (let ((doc (claude-code-ide-transcript-tests--chain-document dir)))
      ;; Its own marker only: no nested document.
      (should (= (claude-code-ide-transcript-tests--count "<!-- claude-code-ide-handover-document" doc) 1))
      (should (equal (claude-code-ide-transcript-document-id doc) "cci-test-h3"))
      (dolist (gone '("cci-test-nested-text-h1" "cci-test-nested-text-h2"
                      "cci-test-old-instruction" "cci-test-bootstrap-h1" "cci-test-bootstrap-h2"
                      "cci-test-thinking-text" "cci-test-reasoning-text" "cci-test-sidechain-text"
                      "cci-test-response-item-text" "cci-test-unknown" "cci-test-broken"
                      "cci-test-result-text"))
        (should-not (string-search gone doc)))
      ;; The original first prompt, one time.
      (should (= (claude-code-ide-transcript-tests--count
                  "cci-test-chain: add mean_of and fmt_report to stats.py." doc)
                 1))
      (should (claude-code-ide-transcript-tests--before-p
               "### Original task" "cci-test-chain: add mean_of" doc))
      ;; Every other user prompt, one time each, in order.
      (let ((prompts '("/model cci-test-model"
                       "cci-test-chain: also add clamp to util.py."
                       "cci-test-chain: rename fmt_report to format_summary with JSON output."
                       "cci-test-chain: revert the clamp change from the first session.")))
        (dolist (prompt prompts)
          (should (= (claude-code-ide-transcript-tests--count prompt doc) 1)))
        (cl-loop for (a b) on prompts while b
                 do (should (claude-code-ide-transcript-tests--before-p a b doc))))
      ;; The prompts are named in the latest turns, not repeated.
      (should (string-search "(P1, the original task above.)" doc))
      (should (string-search "(P5 in the list of user prompts above.)" doc))
      ;; The state summary of the previous target, verbatim.
      (should (string-search "> cci-test-summary-h2: format_summary returns JSON; clamp is reverted." doc))
      (should (string-search "### State summary of the previous target (.handover/cci-test-h2-state.md)" doc))
      ;; The header, the legs and the workspace.
      (should (string-search "- Target provider: codex\n" doc))
      (should (string-search "- Time: 1970-01-01T00:00:00Z\n" doc))
      (should (string-search "started by handover cci-test-h1 (sha256 cci-test-hash-h1)" doc))
      (should (string-search "- Source: claude, conversation cci-test-0000-0000-0000-000000000003, instance cci-test-instance-3, started by handover cci-test-h2 (sha256 cci-test-hash-h2)" doc))
      (should (string-search "- Branch: cci-test-branch\n" doc))
      (should (string-search "cci-test stats" doc))
      (should (string-search "?? .handover/" doc))
      (should (string-search (format "- State summary file: `%s`"
                                     (expand-file-name ".handover/cci-test-h3-state.md" dir))
                             doc))
      ;; The parts are in the order of plan section 4.7.
      (cl-loop for (a b) on '("# Handover document" "## Workspace state"
                              "## Context from the coordinator" "## History of the chain"
                              "### Original task" "### State summary" "### User prompts"
                              "### Latest turns" "## Not carried over" "## Instructions")
               while b
               do (should (claude-code-ide-transcript-tests--before-p a b doc)))
      (should (string-search "cci-test-context: the coordinator wants format_summary kept." doc))
      (should (string-search "- Tool exec: python3 -m pytest -q (exit 1)" doc))
      (should (string-search "Then reply `ready`" doc)))))

(ert-deftest claude-code-ide-test-transcript-handover-document-round-trip ()
  "A document names its ID, its summary file and its original task, for the next leg."
  (claude-code-ide-transcript-tests--with-dir dir
    (let ((doc (claude-code-ide-transcript-handover-document
                :source (list :provider 'claude
                              :transcript (claude-code-ide-transcript-tests--fixture
                                           "claude-leg1.jsonl")
                              :worktree dir)
                :handover-id "cci-test-h9" :summary-file "cci-test-state.md")))
      (should (equal (claude-code-ide-transcript-document-id doc) "cci-test-h9"))
      (should (equal (claude-code-ide-transcript-document-summary-file doc) "cci-test-state.md"))
      (should (equal (claude-code-ide-transcript-document-original-task doc)
                     "cci-test-chain: add mean_of and fmt_report to stats.py."))
      (should (string-search "- Target provider: unknown\n" doc))
      (should (string-search "- Legs of the chain: this is the first handover." doc))
      (should (string-search "is not in a Git working tree." doc))
      ;; No state summary part when no handover started the source.
      (should-not (string-search "### State summary" doc)))))

(ert-deftest claude-code-ide-test-transcript-handover-without-chain ()
  "Without a chain, the original task comes from the document that started the source.
A missing state summary file is named, and the nested document is not copied."
  (claude-code-ide-transcript-tests--with-dir dir
    (let ((doc (claude-code-ide-transcript-handover-document
                :source (list :provider 'claude :worktree dir
                              :transcript (claude-code-ide-transcript-tests--fixture
                                           "claude-leg3.jsonl"))
                :handover-id "cci-test-h4")))
      (should (= (claude-code-ide-transcript-tests--count
                  "cci-test-chain: add mean_of and fmt_report to stats.py." doc)
                 1))
      (should-not (string-search "cci-test-nested-text-h2" doc))
      (should-not (string-search "cci-test-bootstrap-h2" doc))
      (should (string-search "### State summary of the previous target (.handover/cci-test-h2-state.md)\n\nThe file does not exist." doc))
      (should (string-search "cci-test-chain: revert the clamp change" doc))
      (should (string-search (expand-file-name ".handover/cci-test-h4-state.md" dir) doc)))))

(ert-deftest claude-code-ide-test-transcript-handover-start-commit ()
  "The diff stat starts at the :start-commit of the source, or at the commit before its first turn."
  (claude-code-ide-transcript-tests--with-repo dir
    (claude-code-ide-transcript-tests--commit dir "a.txt" "1\n" "cci-test one" "2026-11-17T09:00:00Z")
    (let ((one (claude-code-ide-transcript-tests--git dir "rev-parse" "HEAD")))
      (claude-code-ide-transcript-tests--commit dir "b.txt" "2\n" "cci-test two" "2026-11-17T10:30:00Z")
      (let ((leg (list :provider 'claude :worktree dir
                       :transcript (claude-code-ide-transcript-tests--fixture "claude-leg1.jsonl"))))
        ;; The first turn is at 10:01, so the start is commit one.
        (should (string-search (format "### Diff stat since %s (the start of the source)" one)
                               (claude-code-ide-transcript-handover-document :source leg)))
        (should (string-search "The start commit is unknown."
                               (claude-code-ide-transcript-handover-document
                                :source (plist-put (copy-sequence leg) :start-commit "cci-test-none"))))))))

(defun claude-code-ide-transcript-tests--long-transcript (file count)
  "Write a CC transcript with COUNT prompts and replies to FILE."
  (with-temp-file file
    (dotimes (i count)
      (insert (json-encode `((type . "user") (sessionId . "cci-test-long")
                             (timestamp . ,(format "2026-11-17T10:%02d:%02d.000Z" (/ i 60) (% i 60)))
                             (message (role . "user")
                                      (content . ,(format "cci-test-prompt-%03d %s" i
                                                          (make-string 200 ?p))))))
              "\n"
              (json-encode `((type . "assistant") (sessionId . "cci-test-long")
                             (timestamp . ,(format "2026-11-17T11:%02d:%02d.000Z" (/ i 60) (% i 60)))
                             (message (role . "assistant")
                                      (content . [((type . "text")
                                                   (text . ,(format "cci-test-reply-%03d %s" i
                                                                    (make-string 300 ?r))))
                                                  ((type . "tool_use") (name . "Bash")
                                                   (input (command . ,(format "echo cci-test-%03d" i))))]))))
              "\n"))))

(ert-deftest claude-code-ide-test-transcript-handover-budget ()
  "The budget cuts a long history from the old turns, and the fixed parts stay."
  (claude-code-ide-transcript-tests--with-dir dir
    (let ((file (expand-file-name "cci-test-long.jsonl" dir)))
      (claude-code-ide-transcript-tests--long-transcript file 120)
      (let* ((args (list :source (list :provider 'claude :transcript file :worktree dir)
                         :context "cci-test-context-long" :handover-id "cci-test-h5"))
             (full (apply #'claude-code-ide-transcript-handover-document :budget 1000000 args))
             (doc (apply #'claude-code-ide-transcript-handover-document :budget 12000 args)))
        ;; Without a cut, everything is in the document.
        (should (string-search "cci-test-reply-000" full))
        (should-not (string-search "left out" full))
        ;; With the budget, the document fits.
        (should (<= (length doc) 12000))
        (should (> (length doc) 10000))
        ;; The fixed parts stay.
        (dolist (part (list "<!-- claude-code-ide-handover-document id=cci-test-h5 -->"
                            "# Handover document" "## Workspace state" "cci-test-context-long"
                            (concat "> cci-test-prompt-000 " (make-string 200 ?p))
                            "## Not carried over" "## Instructions"
                            "Then reply `ready` and wait for the next prompt."))
          (should (string-search part doc)))
        ;; The newest turns stay, and the oldest go.
        (should (string-search "cci-test-reply-119" doc))
        (should (string-search "- Tool Bash: echo cci-test-119" doc))
        (should-not (string-search "cci-test-reply-000" doc))
        (should-not (string-search "cci-test-reply-060" doc))
        (should (string-match-p "([0-9]+ older turns are left out because of the size budget.)" doc))
        (should (string-match-p "([0-9]+ earlier prompts are left out because of the size budget.)" doc))
        ;; The newest prompt is in the list, and its turn names it.
        (should (= (claude-code-ide-transcript-tests--count "cci-test-prompt-119" doc) 1))
        (should (string-search "(P120 in the list of user prompts above.)" doc))
        ;; A budget below the fixed parts keeps only the fixed parts.
        (let ((tiny (apply #'claude-code-ide-transcript-handover-document :budget 100 args)))
          (should (string-search (concat "> cci-test-prompt-000 " (make-string 200 ?p)) tiny))
          (should (string-search "## Instructions" tiny))
          (should (string-search "cci-test-context-long" tiny))
          (should-not (string-search "### Latest turns" tiny))
          (should-not (string-search "cci-test-reply-" tiny)))))))

(ert-deftest claude-code-ide-test-transcript-document-other-sessions ()
  "The part about the other sessions comes right after the workspace state.
The budget never cuts it, and a document without :others has no such part."
  (claude-code-ide-transcript-tests--with-dir dir
    (let ((file (expand-file-name "cci-test-long.jsonl" dir)))
      (claude-code-ide-transcript-tests--long-transcript file 120)
      (let* ((args (list :source (list :provider 'claude :transcript file :worktree dir)
                         :handover-id "cci-test-h6" :session-server nil))
             (lines '("plan (claude, cci-test-1): idle; handed over by this batch next"
                      "coder (codex, cci-test-2): working")))
        (dolist (budget '(12000 100))
          (let* ((doc (apply #'claude-code-ide-transcript-handover-document
                             :others lines :budget budget args))
                 (part (string-search "## Other sessions in this worktree" doc))
                 (workspace (string-search "## Workspace state" doc)))
            (should part)
            (should (= part (string-match "^## " doc (1+ workspace))))
            (dolist (line lines)
              (should (string-search (concat "\n- " line "\n") doc)))
            (should (string-search "They can change files at the same time as you." doc))
            (should (string-search "The owner of each change in the workspace state above is not known."
                                   doc))
            (should (string-search "coordinate with that session or ask the user." doc))))
        (should-not (string-search "## Other sessions"
                                   (apply #'claude-code-ide-transcript-handover-document args)))))))

(ert-deftest claude-code-ide-test-transcript-fit ()
  "The fit keeps the newest entries and counts the others."
  (should (equal (claude-code-ide-transcript--fit "H" '("aaa" "bbb" "ccc") 100 "(%d out)")
                 '("H\n\naaa\n\nbbb\n\nccc" . 3)))
  (should (equal (claude-code-ide-transcript--fit "H" '("aaa" "bbb" "ccc") 16 "(%d out)")
                 '("H\n\naaa\n\nbbb\n\nccc" . 3)))
  (let ((fit (claude-code-ide-transcript--fit "H" '("aaa" "bbb" "ccc") 15 "(%d out)")))
    (should (equal fit '("H\n\n(2 out)\n\nccc" . 1)))
    (should (<= (length (car fit)) 15)))
  (should (equal (claude-code-ide-transcript--fit "H" '("aaaaaaaaaa") 10 "(%d out)")
                 '("H\n\n(1 out)" . 0)))
  (should-not (claude-code-ide-transcript--fit "Heading" '("aaa") 3 "(%d out)")))

(ert-deftest claude-code-ide-test-transcript-merge-source-leg ()
  "A chain leg of the same conversation gives the source its missing values only."
  (let ((source '(:provider claude :native-id "cci-test-n" :transcript "/cci-test/a.jsonl"))
        (record '(:provider codex :native-id "cci-test-n" :summary-file "cci-test-s.md")))
    (should (claude-code-ide-transcript--same-leg-p source record))
    (should-not (claude-code-ide-transcript--same-leg-p source '(:native-id "cci-test-other")))
    (should (claude-code-ide-transcript--same-leg-p '(:transcript "/cci-test/a.jsonl")
                                                    '(:transcript "/cci-test/a.jsonl")))
    (should-not (claude-code-ide-transcript--same-leg-p '(:provider claude) '(:provider claude)))
    (let ((merged (claude-code-ide-transcript--merge-legs source record)))
      (should (eq (plist-get merged :provider) 'claude))
      (should (equal (plist-get merged :summary-file) "cci-test-s.md"))
      (should (equal (plist-get merged :transcript) "/cci-test/a.jsonl")))))

(ert-deftest claude-code-ide-test-transcript-instance-leg ()
  "An instance gives its leg; its transcript file comes from its provider."
  (let ((claude-code-ide-provider--registry nil)
        (file (claude-code-ide-transcript-tests--fixture "claude-leg1.jsonl")))
    (claude-code-ide-register-provider (claude-code-ide-transcript-tests--stub-provider file))
    (should (equal (claude-code-ide-transcript-instance-leg
                    (claude-code-ide-instance-create :id "cci-test-i" :provider 'claude
                                                     :project-root "/cci-test/p"))
                   (list :provider 'claude :instance-id "cci-test-i" :native-id nil
                         :transcript file :worktree "/cci-test/p")))
    ;; A provider without a transcript operation, or no provider, gives no file.
    (should-not (plist-get (claude-code-ide-transcript-instance-leg
                            (claude-code-ide-instance-create :id "cci-test-j" :provider 'cci-test-none))
                           :transcript))))

;;; Review fixes

(ert-deftest claude-code-ide-test-transcript-claude-prompt-blocks ()
  "Each text block of a CC prompt is cleaned on its own.
A CLI block, such as a reminder or an interrupt marker, drops only
itself; the text of the person stays."
  (let ((record (lambda (content)
                  `((type . "user") (message (role . "user") (content . ,content))))))
    (should (equal (claude-code-ide-transcript--claude-prompt
                    (funcall record '(((type . "text") (text . "<system-reminder>cci-test</system-reminder>"))
                                      ((type . "text") (text . "cci-test-real-prompt"))
                                      ((type . "image")))))
                   "cci-test-real-prompt\n[image]"))
    (should-not (claude-code-ide-transcript--claude-prompt
                 (funcall record '(((type . "text") (text . "<system-reminder>cci-test</system-reminder>"))
                                   ((type . "text") (text . "[Request interrupted by user]"))))))
    (should-not (claude-code-ide-transcript--claude-prompt
                 (funcall record "[Request interrupted by user for tool use]")))
    (should (equal (claude-code-ide-transcript--claude-prompt (funcall record " cci-test-plain "))
                   "cci-test-plain"))))

(ert-deftest claude-code-ide-test-transcript-interrupt-markers ()
  "The interrupt markers of the CC CLI are not prompts."
  (should-not (claude-code-ide-transcript--claude-clean-prompt "[Request interrupted by user]"))
  (should-not (claude-code-ide-transcript--claude-clean-prompt
               "[Request interrupted by user for tool use]"))
  (should (equal (claude-code-ide-transcript--claude-clean-prompt
                  "cci-test: [Request interrupted by user] is a phrase")
                 "cci-test: [Request interrupted by user] is a phrase")))

(ert-deftest claude-code-ide-test-transcript-large-records ()
  "A 1 MB tool result in an imported rollout and a 1 MB CC command read without error."
  (claude-code-ide-transcript-tests--with-dir dir
    (let ((codex (expand-file-name "cci-test-large-codex.jsonl" dir))
          (claude (expand-file-name "cci-test-large-claude.jsonl" dir))
          (big (make-string 1048576 ?x)))
      (with-temp-file codex
        (dolist (payload
                 `(((type . "user_message") (message . "cci-test-large prompt"))
                   ((type . "agent_message")
                    (message . ,(concat "[external_agent_tool_call: Bash]\ncommand: cci-test\n"
                                        "[/external_agent_tool_call]\n"
                                        "[external_agent_tool_result]\n" big
                                        "\n[/external_agent_tool_result]\ncci-test-after-result")))
                   ((type . "agent_message")
                    (message . ,(concat "[external_agent_tool_result]\n" big)))))
          (insert (json-encode `((timestamp . "2026-11-17T10:00:00Z") (type . "event_msg")
                                 (payload . ,payload)))
                  "\n")))
      (should (equal (claude-code-ide-transcript-read-codex codex)
                     '((:role user :text "cci-test-large prompt" :tools nil
                              :time "2026-11-17T10:00:00Z")
                       (:role assistant :text "cci-test-after-result"
                              :tools ("Bash: command: cci-test")
                              :time "2026-11-17T10:00:00Z"))))
      (with-temp-file claude
        (insert (json-encode `((type . "user") (timestamp . "2026-11-17T10:00:00Z")
                               (message (role . "user")
                                        (content . ,(concat "<bash-input>" big "</bash-input>")))))
                "\n"
                (json-encode `((type . "user") (timestamp . "2026-11-17T10:01:00Z")
                               (message (role . "user")
                                        (content . ,(concat "<command-name>/cci-test</command-name>"
                                                            "<command-args>" big
                                                            "</command-args>")))))
                "\n"))
      (let ((turns (claude-code-ide-transcript-read-claude claude)))
        (should (= (length turns) 2))
        (should (string-prefix-p "! xxx" (plist-get (nth 0 turns) :text)))
        (should (string-prefix-p "/cci-test xxx" (plist-get (nth 1 turns) :text)))))))

(ert-deftest claude-code-ide-test-transcript-bad-record-skipped ()
  "A record whose handling signals an error is skipped, and the read goes on."
  (let ((real-assistant (symbol-function 'claude-code-ide-transcript--claude-assistant))
        (real-tools (symbol-function 'claude-code-ide-transcript--codex-tools)))
    (cl-letf (((symbol-function 'claude-code-ide-transcript--claude-assistant)
               (lambda (record root)
                 (if (equal (alist-get 'uuid record) "cci-test-uuid-0001-04")
                     (error "cci-test bad record")
                   (funcall real-assistant record root))))
              ((symbol-function 'claude-code-ide-transcript--codex-tools)
               (lambda (item root)
                 (if (equal (alist-get 'type item) "CommandExecution")
                     (error "cci-test bad item")
                   (funcall real-tools item root)))))
      (let ((turns (claude-code-ide-transcript-read-claude
                    (claude-code-ide-transcript-tests--fixture "claude-leg1.jsonl")
                    claude-code-ide-transcript-tests--root)))
        (should (= (length turns) 5))
        (should-not (string-search "I look at the project" (plist-get (nth 1 turns) :text))))
      (let ((turns (claude-code-ide-transcript-read-codex
                    (claude-code-ide-transcript-tests--fixture "codex-leg2.jsonl")
                    claude-code-ide-transcript-tests--root)))
        (should (equal (plist-get (nth 3 turns) :tools)
                       '("apply_patch: update stats.py" "mcp: emacs-tools/getDiagnostics")))))))

(ert-deftest claude-code-ide-test-transcript-summary-cut ()
  "A long state summary is cut at the end, with the \"> \" of each line counted."
  (let* ((summary (mapconcat (lambda (i) (format "cci-test-line-%02d" i)) (number-sequence 1 50) "\n"))
         (heading "### State summary of the previous target (cci-test.md)\n\n")
         (full (claude-code-ide-transcript--render-summary "cci-test.md" summary 100000)))
    (should (equal full (concat heading (claude-code-ide-transcript--quote summary))))
    ;; The exact size fits; one character less cuts.
    (should (equal (claude-code-ide-transcript--render-summary "cci-test.md" summary (length full))
                   full))
    (let ((cut (claude-code-ide-transcript--render-summary "cci-test.md" summary (1- (length full)))))
      (should (<= (length cut) (1- (length full))))
      (should (string-suffix-p "\n> [... cut]" cut)))
    (dolist (budget '(120 200 333 500))
      (let ((cut (claude-code-ide-transcript--render-summary "cci-test.md" summary budget)))
        (should cut)
        (should (<= (length cut) budget))
        (should (string-prefix-p (concat heading "> cci-test-line-01") cut))
        (should (string-suffix-p "> [... cut]" cut))
        (dolist (line (cdr (split-string cut "\n\n")))
          (dolist (quoted (split-string line "\n"))
            (should (string-prefix-p ">" quoted))))))
    ;; Not even the note fits.
    (should-not (claude-code-ide-transcript--render-summary "cci-test.md" summary 60))
    (should (equal (claude-code-ide-transcript--render-summary "cci-test.md" nil 100)
                   (concat heading "The file does not exist.")))))

(ert-deftest claude-code-ide-test-transcript-long-summary-in-document ()
  "In a document, a long state summary is cut, not dropped."
  (claude-code-ide-transcript-tests--with-dir dir
    (claude-code-ide-transcript-tests--write
     (expand-file-name ".handover/cci-test-h2-state.md" dir)
     (mapconcat (lambda (i) (format "cci-test-summary-line-%03d" i)) (number-sequence 1 400) "\n"))
    (let ((doc (claude-code-ide-transcript-handover-document
                :source (list :provider 'claude :worktree dir
                              :transcript (claude-code-ide-transcript-tests--fixture
                                           "claude-leg3.jsonl"))
                :handover-id "cci-test-h6" :budget 8000)))
      (should (<= (length doc) 8000))
      (should (string-search "> cci-test-summary-line-001" doc))
      (should (string-search "> [... cut]" doc))
      (should-not (string-search "cci-test-summary-line-400" doc)))))

(ert-deftest claude-code-ide-test-transcript-relative-text-boundaries ()
  "ROOT is removed only as a whole path, with case."
  (let ((root "/a/proj"))
    (should (equal (claude-code-ide-transcript--relative-text "cat /a/proj/x.el" root) "cat x.el"))
    (should (equal (claude-code-ide-transcript--relative-text "ls /a/proj" root) "ls ."))
    (should (equal (claude-code-ide-transcript--relative-text "ls /a/proj /a/proj/y" root) "ls . y"))
    (should (equal (claude-code-ide-transcript--relative-text "cd \"/a/proj\"; ls" root) "cd \".\"; ls"))
    (dolist (text '("ls /a/proj-other" "ls /a/proj.bak" "ls /b/a/proj/x" "ls /a/projx"
                    "ls /A/PROJ/x" "ls x/a/proj"))
      (should (equal (claude-code-ide-transcript--relative-text text root) text)))
    (let ((case-fold-search t))
      (should (equal (claude-code-ide-transcript--relative-text "ls /A/PROJ/x" root) "ls /A/PROJ/x")))
    (should (equal (claude-code-ide-transcript--relative-text "ls /a/proj/x" "/a/proj/") "ls x"))))

(ert-deftest claude-code-ide-test-transcript-marker-first-line ()
  "The handover marker counts only on the first line of a prompt."
  (should (equal (claude-code-ide-transcript-document-id
                  "<!-- claude-code-ide-handover-document id=cci-test-a -->\n# Handover document")
                 "cci-test-a"))
  (should (equal (claude-code-ide-transcript-document-id
                  "\n  <!-- claude-code-ide-handover-document id=cci-test-b -->\nx")
                 "cci-test-b"))
  (should-not (claude-code-ide-transcript-document-id
               "cci-test: look at this\n<!-- claude-code-ide-handover-document id=cci-test-c -->"))
  (should-not (claude-code-ide-transcript-document-id
               "cci-test <!-- claude-code-ide-handover-document id=cci-test-d -->"))
  ;; A prompt that quotes a marker later is a normal prompt.
  (let* ((quoting (list :role 'user :time nil :tools nil
                        :text "cci-test-quote\n<!-- claude-code-ide-handover-document id=cci-test-e -->"))
         (split (claude-code-ide-transcript--split-bootstrap
                 (list quoting (list :role 'assistant :text "cci-test-reply" :tools nil :time nil)))))
    (should (= (length (car split)) 2))
    (should-not (cdr split))))

(ert-deftest claude-code-ide-test-transcript-codex-resumed-import ()
  "An imported rollout that was resumed keeps its imported history.
The events before the first item_completed record give the history;
after it, the items give the turns, and the repeated events are not used."
  (claude-code-ide-transcript-tests--with-dir dir
    (let ((file (expand-file-name "cci-test-resumed.jsonl" dir))
          (event (lambda (minute payload)
                   (json-encode `((timestamp . ,(format "2026-11-17T10:%02d:00Z" minute))
                                  (type . "event_msg") (payload . ,payload)))))
          (item (lambda (minute item)
                  (json-encode `((timestamp . ,(format "2026-11-17T10:%02d:00Z" minute))
                                 (type . "event_msg")
                                 (payload (type . "item_completed") (item . ,item)))))))
      ;; With and without a task_started record before the resume.
      (dolist (task '(nil t))
        (with-temp-file file
          (insert (json-encode '((type . "session_meta")
                                 (payload (id . "cci-test-resumed") (history_mode . "legacy"))))
                  "\n"
                  (funcall event 1 '((type . "user_message") (message . "cci-test-imported prompt"))) "\n"
                  (funcall event 2 '((type . "agent_message") (message . "cci-test-imported reply"))) "\n"
                  (if task (concat (funcall event 3 '((type . "task_started") (turn_id . "cci-test"))) "\n") "")
                  ;; The resume: an event and its item for each new message.
                  (funcall event 3 '((type . "user_message") (message . "cci-test-new prompt"))) "\n"
                  (funcall item 3 '((type . "UserMessage")
                                    (content . [((type . "text") (text . "cci-test-new prompt"))]))) "\n"
                  (funcall event 4 '((type . "agent_message") (message . "cci-test-new reply"))) "\n"
                  (funcall item 4 '((type . "AgentMessage")
                                    (content . [((type . "Text") (text . "cci-test-new reply"))]))) "\n"))
        (should (equal (mapcar (lambda (turn) (list (plist-get turn :role) (plist-get turn :text)))
                               (claude-code-ide-transcript-read-codex file))
                       '((user "cci-test-imported prompt") (assistant "cci-test-imported reply")
                         (user "cci-test-new prompt") (assistant "cci-test-new reply"))))))))

(ert-deftest claude-code-ide-test-transcript-original-task-not-found ()
  "A document without an original task gives nil, and the next document says so.
The first listed prompt is then P1."
  (should-not (claude-code-ide-transcript-document-original-task
               (concat "<!-- claude-code-ide-handover-document id=cci-test-n -->\n"
                       "### Original task (the first user prompt of the chain; it can be out of date)\n\n"
                       "Not found in the transcripts.\n\n## Not carried over\n")))
  (claude-code-ide-transcript-tests--with-dir dir
    (let ((file (expand-file-name "cci-test-no-task.jsonl" dir)))
      (with-temp-file file
        (insert (json-encode
                 `((type . "user") (timestamp . "2026-11-17T10:00:00Z")
                   (message (role . "user")
                            (content . ,(concat "<!-- claude-code-ide-handover-document id=cci-test-n -->\n"
                                                "### Original task (x)\n\nNot found in the transcripts.\n")))))
                "\n"
                (json-encode '((type . "user") (timestamp . "2026-11-17T10:01:00Z")
                               (message (role . "user") (content . "cci-test-next prompt"))))
                "\n"))
      (let ((doc (claude-code-ide-transcript-handover-document
                  :source (list :provider 'claude :transcript file :worktree dir)
                  :handover-id "cci-test-h7")))
        (should (string-search "it can be out of date)\n\nNot found in the transcripts." doc))
        (should (string-search "### User prompts of the chain, oldest first\n" doc))
        (should-not (string-search "(P1 is the original task)" doc))
        (should (string-search "- P1: User, leg 1 (claude)" doc))
        (should (string-search "(P1 in the list of user prompts above.)" doc))
        (should-not (string-search "the original task above" doc))))))

(ert-deftest claude-code-ide-test-transcript-read-once ()
  "Each transcript is read one time, and each turn is rendered one time.
The Codex start commit comes from the same read."
  (let ((reads nil) (renders 0) (metas 0)
        (real-map (symbol-function 'claude-code-ide-transcript--map-records))
        (real-render (symbol-function 'claude-code-ide-transcript--render-turn)))
    (cl-letf (((symbol-function 'claude-code-ide-transcript--map-records)
               (lambda (file &rest args)
                 (push file reads)
                 (apply real-map file args)))
              ((symbol-function 'claude-code-ide-transcript--render-turn)
               (lambda (&rest args)
                 (setq renders (1+ renders))
                 (apply real-render args)))
              ((symbol-function 'claude-code-ide-transcript-codex-meta)
               (lambda (&rest _) (setq metas (1+ metas)) nil))
              ((symbol-function 'claude-code-ide-transcript-workspace-state)
               (lambda (dir since) (list :worktree dir :git nil :cci-test-since since))))
      (let* ((claude (claude-code-ide-transcript-tests--fixture "claude-leg1.jsonl"))
             (codex (claude-code-ide-transcript-tests--fixture "codex-leg2.jsonl"))
             (since nil))
        (cl-letf* ((real-state (symbol-function 'claude-code-ide-transcript-workspace-state))
                   ((symbol-function 'claude-code-ide-transcript-workspace-state)
                    (lambda (dir commit) (setq since commit) (funcall real-state dir commit))))
          (claude-code-ide-transcript-handover-document
           :source (list :provider 'codex :transcript codex :worktree "/cci-test/none")
           :chain (list (list :provider 'claude :transcript claude))
           :handover-id "cci-test-h8"))
        (should (equal (sort reads #'string<) (sort (list claude codex) #'string<)))
        (should (= metas 0))
        (should (equal since "0123456789abcdef0123456789abcdef01234567"))
        ;; 5 turns of leg 1 and 2 of leg 2 (its bootstrap is left out).
        (should (= renders 7))))))

;;; References to the source sessions

(defun claude-code-ide-transcript-tests--json (file object)
  "Write OBJECT as JSON to FILE."
  (claude-code-ide-transcript-tests--write file (json-encode object)))

(defconst claude-code-ide-transcript-tests--server
  '((command . "cci-test-server") (args . ["cci-test"]))
  "Configuration of a synthetic MCP server.")

(ert-deftest claude-code-ide-test-transcript-budget-default ()
  "The default budget is 100000 characters."
  (should (= (eval (car (get 'claude-code-ide-transcript-budget 'standard-value))) 100000))
  (should (equal (eval (car (get 'claude-code-ide-handover-session-server 'standard-value)))
                 "claude-sessions"))
  (should (equal (eval (car (get 'claude-code-ide-handover-session-server-providers
                                 'standard-value)))
                 '(claude))))

(ert-deftest claude-code-ide-test-transcript-session-server-claude ()
  "Claude Code has the server in the user scope, the local scope, or .mcp.json."
  (claude-code-ide-transcript-tests--with-dir home
    (let ((work (expand-file-name "cci-test-work" home))
          (other (expand-file-name "cci-test-other" home))
          (config (expand-file-name ".claude.json" home))
          (claude-code-ide-handover-session-server "claude-sessions"))
      (make-directory work t)
      (make-directory other t)
      ;; No configuration file.
      (should-not (claude-code-ide-transcript-session-server-p 'claude work))
      ;; A broken file.
      (claude-code-ide-transcript-tests--write config "{\"mcpServers\": ")
      (should-not (claude-code-ide-transcript-session-server-p 'claude work))
      ;; Another server only.
      (claude-code-ide-transcript-tests--json
       config `((mcpServers (cci-test-other . ,claude-code-ide-transcript-tests--server))))
      (should-not (claude-code-ide-transcript-session-server-p 'claude work))
      ;; The user scope.
      (claude-code-ide-transcript-tests--json
       config `((mcpServers (claude-sessions . ,claude-code-ide-transcript-tests--server))))
      (should (claude-code-ide-transcript-session-server-p 'claude work))
      (should (claude-code-ide-transcript-session-server-p 'claude nil))
      ;; The local scope: only in the project entry of the worktree.
      (claude-code-ide-transcript-tests--json
       config `((projects (,(intern work)
                           (mcpServers (claude-sessions . ,claude-code-ide-transcript-tests--server))))))
      (should (claude-code-ide-transcript-session-server-p 'claude work))
      (should (claude-code-ide-transcript-session-server-p 'claude (file-name-as-directory work)))
      (should-not (claude-code-ide-transcript-session-server-p 'claude other))
      ;; The project scope: .mcp.json of the worktree, when it is approved.
      (claude-code-ide-transcript-tests--json
       config `((projects (,(intern work) (enabledMcpjsonServers . ["claude-sessions"])))))
      (claude-code-ide-transcript-tests--json
       (expand-file-name ".mcp.json" work)
       `((mcpServers (claude-sessions . ,claude-code-ide-transcript-tests--server))))
      (should (claude-code-ide-transcript-session-server-p 'claude work))
      (should-not (claude-code-ide-transcript-session-server-p 'claude other))
      (claude-code-ide-transcript-tests--json
       config `((projects (,(intern work) (enabledMcpjsonServers . ["claude-sessions"])
                           (disabledMcpjsonServers . ["claude-sessions"])))))
      (should-not (claude-code-ide-transcript-session-server-p 'claude work))
      ;; Another server name, and no server name.
      (claude-code-ide-transcript-tests--json
       config `((mcpServers (claude-sessions . ,claude-code-ide-transcript-tests--server))))
      (let ((claude-code-ide-handover-session-server "cci-test-other"))
        (should-not (claude-code-ide-transcript-session-server-p 'claude work)))
      (let ((claude-code-ide-handover-session-server nil))
        (should-not (claude-code-ide-transcript-session-server-p 'claude work)))
      ;; CLAUDE_CONFIG_DIR moves the configuration file.
      (delete-file (expand-file-name ".mcp.json" work))
      (let ((process-environment (cons (concat "CLAUDE_CONFIG_DIR=" other) process-environment)))
        (should-not (claude-code-ide-transcript-session-server-p 'claude work))
        (claude-code-ide-transcript-tests--json
         (expand-file-name ".claude.json" other)
         `((mcpServers (claude-sessions . ,claude-code-ide-transcript-tests--server))))
        (should (claude-code-ide-transcript-session-server-p 'claude work)))
      ;; Another provider.
      (should-not (claude-code-ide-transcript-session-server-p 'cci-test-none work)))))

(ert-deftest claude-code-ide-test-transcript-session-server-codex ()
  "Codex has the server when config.toml in CODEX_HOME has its table."
  (claude-code-ide-transcript-tests--with-dir home
    (let ((config (expand-file-name "codex-home/config.toml" home))
          (claude-code-ide-handover-session-server "claude-sessions"))
      (should-not (claude-code-ide-transcript-session-server-p 'codex))
      (dolist (case
               '(("[mcp_servers.claude-sessions]\ncommand = \"cci-test\"\n" . t)
                 ("model = \"cci-test\"\n\n  [ mcp_servers.\"claude-sessions\" ]  # cci-test\ncommand = \"x\"\n" . t)
                 ("[mcp_servers.'claude-sessions']\ncommand = \"x\"\n" . t)
                 ("mcp_servers.claude-sessions = { command = \"x\" }\n" . t)
                 ("[mcp_servers.claude-sessions]\ncommand = \"x\"\nenabled = false\n" . nil)
                 ("[mcp_servers.claude-sessions]\ncommand = \"x\"\n[mcp_servers.other]\nenabled = false\n" . t)
                 ("[mcp_servers.cci-test-other]\ncommand = \"x\"\n" . nil)
                 ("[mcp_servers.claude-sessions-2]\ncommand = \"x\"\n" . nil)
                 ("# [mcp_servers.claude-sessions]\n" . nil)
                 ("[MCP_SERVERS.CLAUDE-SESSIONS]\n" . nil)))
        (claude-code-ide-transcript-tests--write config (car case))
        (should (eq (and (claude-code-ide-transcript-session-server-p 'codex) t) (cdr case))))
      ;; Without CODEX_HOME, the file is HOME/.codex/config.toml.
      (let ((process-environment (cons "CODEX_HOME" process-environment)))
        (should-not (claude-code-ide-transcript-session-server-p 'codex))
        (claude-code-ide-transcript-tests--write
         (expand-file-name ".codex/config.toml" home) "[mcp_servers.claude-sessions]\n")
        (should (claude-code-ide-transcript-session-server-p 'codex))))))

(ert-deftest claude-code-ide-test-transcript-session-tool-names ()
  "Each target names the tools in its own form."
  (let ((claude-code-ide-handover-session-server "claude-sessions"))
    (should (equal (claude-code-ide-transcript-session-tool 'claude 'get_session_outline)
                   "mcp__claude-sessions__get_session_outline"))
    (should (equal (claude-code-ide-transcript-session-tool 'codex 'get_messages)
                   "mcp__claude_sessions__get_messages"))
    (should-not (claude-code-ide-transcript-session-tool 'cci-test-none 'get_messages))
    (should-not (claude-code-ide-transcript-session-tool nil 'get_messages))))

(defun claude-code-ide-transcript-tests--references (doc)
  "Return the \"Source sessions\" part of DOC."
  (let ((start (string-search "## Source sessions" doc)))
    (should start)
    (substring doc start (string-search "## History of the chain" doc))))

(ert-deftest claude-code-ide-test-transcript-references-every-leg ()
  "The \"Source sessions\" part has an entry for each leg, and marks the source."
  (claude-code-ide-transcript-tests--with-repo dir
    (let* ((doc (claude-code-ide-transcript-tests--chain-document dir :session-server nil))
           (refs (claude-code-ide-transcript-tests--references doc)))
      (should (claude-code-ide-transcript-tests--before-p "## Context from the coordinator"
                                                          "## Source sessions" doc))
      (dolist (entry
               `(("### Leg 1: claude\n" "cci-test-0000-0000-0000-000000000001" "claude-leg1.jsonl"
                  "- Started: 2026-11-17T10:01:00.000Z" "- Ended: 2026-11-17T10:15:00.000Z, at record 20 ")
                 ("### Leg 2: codex\n" "cci-test-codex-0002" "codex-leg2.jsonl"
                  "- Started: 2026-11-17T11:03:00.000Z" "- Ended: 2026-11-17T11:11:00.000Z, at record 18 ")
                 ("### Leg 3: claude (the source: this leg just ended)\n"
                  "cci-test-0000-0000-0000-000000000003" "claude-leg3.jsonl"
                  "- Started: 2026-11-17T10:01:00.000Z" "- Ended: 2026-11-17T10:06:00.000Z, at record 8 ")))
        (dolist (part entry)
          (should (string-search part refs))))
      (should (string-search (format "- Transcript: `%s`"
                                     (claude-code-ide-transcript-tests--fixture "codex-leg2.jsonl"))
                             refs))
      (should (= (claude-code-ide-transcript-tests--count "(the source" refs) 1))
      (should (= (claude-code-ide-transcript-tests--count "- Read it with: the file" refs) 3)))))

(ert-deftest claude-code-ide-test-transcript-references-fallback ()
  "Without the server, the document names only the files, with safe commands."
  (claude-code-ide-transcript-tests--with-repo dir
    ;; The target is Codex, and the temporary CODEX_HOME has no configuration.
    (let ((refs (claude-code-ide-transcript-tests--references
                 (claude-code-ide-transcript-tests--chain-document dir))))
      (should-not (string-search "mcp__" refs))
      (should-not (string-search "claude-sessions" refs))
      (should (string-search "Never read a whole file." refs))
      (should (string-search "grep -n -o" refs))
      (should (string-search "jq -c 'select(.type==\"user\" or .type==\"assistant\")" refs))
      (should (string-search "jq -c 'select(.payload.type==\"item_completed\" or" refs))
      (should (= (claude-code-ide-transcript-tests--count "- Read it with: the file" refs) 3)))
    ;; A nil server name turns the references to the tools off.
    (let ((claude-code-ide-handover-session-server nil))
      (should-not (string-search "mcp__" (claude-code-ide-transcript-tests--chain-document
                                          dir :session-server t))))
    ;; An unknown target cannot use the tools.
    (should-not (string-search "mcp__" (claude-code-ide-transcript-tests--chain-document
                                        dir :session-server t :target-provider nil)))))

(ert-deftest claude-code-ide-test-transcript-references-server ()
  "With the server, the document asks the target to use its tools for the CC legs.
A Codex leg uses its file, unless the server reads Codex sessions."
  (claude-code-ide-transcript-tests--with-repo dir
    (let ((claude-code-ide-handover-session-server "claude-sessions"))
      ;; Found in the Codex configuration of the target.
      (claude-code-ide-transcript-tests--write
       (expand-file-name "codex-home/config.toml" dir) "[mcp_servers.claude-sessions]\n")
      (let ((refs (claude-code-ide-transcript-tests--references
                   (claude-code-ide-transcript-tests--chain-document dir))))
        (should (string-search "Read the source sessions with the claude-sessions tools when you need a detail:" refs))
        (should (string-search "`mcp__claude_sessions__get_session_outline`" refs))
        (should (string-search "`mcp__claude_sessions__get_messages`" refs))
        (should (string-search "`limit` 100" refs))
        (should (string-search "always give `positions`" refs))
        (should-not (string-search "mcp__claude-sessions__" refs))
        (should (string-search "the claude-sessions tools (conversation_id cci-test-0000-0000-0000-000000000001), or the file" refs))
        (should (string-search "the claude-sessions tools (conversation_id cci-test-0000-0000-0000-000000000003), or the file" refs))
        ;; The Codex leg uses its file.
        (should (string-search "cci-test-codex-0002" refs))
        (should-not (string-search "(conversation_id cci-test-codex-0002)" refs))
        ;; The file reference stays as the fallback.
        (should (string-search "Without these tools, read the files." refs)))
      ;; A Claude Code target, found in its configuration.
      (claude-code-ide-transcript-tests--json
       (expand-file-name ".claude.json" dir)
       `((mcpServers (claude-sessions . ,claude-code-ide-transcript-tests--server))))
      (let ((refs (claude-code-ide-transcript-tests--references
                   (claude-code-ide-transcript-tests--chain-document dir :target-provider 'claude))))
        (should (string-search "`mcp__claude-sessions__get_session_outline`" refs)))
      ;; When the server reads Codex sessions too, the Codex leg uses it.
      (let ((claude-code-ide-handover-session-server-providers '(claude codex)))
        (should (string-search "(conversation_id cci-test-codex-0002)"
                               (claude-code-ide-transcript-tests--chain-document dir)))))))

(ert-deftest claude-code-ide-test-transcript-references-codex-source ()
  "A Codex source with the server present gets a file reference."
  (claude-code-ide-transcript-tests--with-dir dir
    (claude-code-ide-transcript-tests--json
     (expand-file-name ".claude.json" dir)
     `((mcpServers (claude-sessions . ,claude-code-ide-transcript-tests--server))))
    (let* ((doc (claude-code-ide-transcript-handover-document
                 :source (list :provider 'codex :worktree dir
                               :transcript (claude-code-ide-transcript-tests--fixture
                                            "codex-leg2.jsonl"))
                 :target-provider 'claude :handover-id "cci-test-h10"))
           (refs (claude-code-ide-transcript-tests--references doc)))
      ;; The ID comes from the session metadata.
      (should (string-search "### Leg 1: codex (the source: this leg just ended)" refs))
      (should (string-search "- Conversation ID: cci-test-codex-0002" refs))
      (should (string-search "- Read it with: the file" refs))
      (should-not (string-search "mcp__" refs))
      (should (string-search "jq -c 'select(.payload.type==\"item_completed\" or" refs)))))

(ert-deftest claude-code-ide-test-transcript-references-not-cut ()
  "The budget never cuts the \"Source sessions\" part."
  (claude-code-ide-transcript-tests--with-repo dir
    (let ((doc (claude-code-ide-transcript-tests--chain-document dir :budget 100)))
      (should (string-search "### Leg 3: claude (the source: this leg just ended)" doc))
      (should (string-search "Never read a whole file." doc))
      (should-not (string-search "### Latest turns" doc)))))

;;; Review fixes of the references

(ert-deftest claude-code-ide-test-transcript-claude-server-list-values ()
  "A list value of the project entry that is not an array counts as empty."
  (claude-code-ide-transcript-tests--with-dir home
    (let ((work (expand-file-name "cci-test-work" home))
          (claude-code-ide-handover-session-server "claude-sessions"))
      (make-directory work t)
      (claude-code-ide-transcript-tests--json
       (expand-file-name ".mcp.json" work)
       `((mcpServers (claude-sessions . ,claude-code-ide-transcript-tests--server))))
      (dolist (value (list t 5 '((cci-test . 1)) "claude-sessions"))
        (claude-code-ide-transcript-tests--json
         (expand-file-name ".claude.json" home)
         `((projects (,(intern work) (enableAllProjectMcpServers . t)
                      (disabledMcpjsonServers . ,value)
                      (disabledMcpServers . ,value)
                      (enabledMcpjsonServers . ,value)))))
        (should (claude-code-ide-transcript-session-server-p 'claude work))))))

(ert-deftest claude-code-ide-test-transcript-claude-server-approval ()
  "A server of .mcp.json counts only when Claude Code approved it.
A server in disabledMcpServers of the project entry never counts."
  (claude-code-ide-transcript-tests--with-dir home
    (let ((work (expand-file-name "cci-test-work" home))
          (config (expand-file-name ".claude.json" home))
          (claude-code-ide-handover-session-server "claude-sessions"))
      (make-directory work t)
      (claude-code-ide-transcript-tests--json
       (expand-file-name ".mcp.json" work)
       `((mcpServers (claude-sessions . ,claude-code-ide-transcript-tests--server))))
      (dolist (case
               `((nil . nil)
                 (((projects (,(intern work) (cci-test . 1)))) . nil)
                 (((projects (,(intern work) (enabledMcpjsonServers . ["cci-test-other"])))) . nil)
                 (((projects (,(intern work) (enabledMcpjsonServers . ["claude-sessions"])))) . t)
                 (((projects (,(intern work) (enableAllProjectMcpServers . t)))) . t)
                 (((projects (,(intern work) (enableAllProjectMcpServers . :json-false)))) . nil)
                 (((projects (,(intern work) (enableAllProjectMcpServers . t)
                              (disabledMcpjsonServers . ["claude-sessions"])))) . nil)
                 (((projects (,(intern work) (enabledMcpjsonServers . ["claude-sessions"])
                              (disabledMcpServers . ["claude-sessions"])))) . nil)))
        (if (car case)
            (claude-code-ide-transcript-tests--json config (car case))
          (when (file-exists-p config) (delete-file config)))
        (should (eq (claude-code-ide-transcript-session-server-p 'claude work) (cdr case))))
      ;; disabledMcpServers also turns off the user and the local scope.
      (delete-file (expand-file-name ".mcp.json" work))
      (claude-code-ide-transcript-tests--json
       config `((mcpServers (claude-sessions . ,claude-code-ide-transcript-tests--server))
                (projects (,(intern work)
                           (mcpServers (claude-sessions . ,claude-code-ide-transcript-tests--server))
                           (disabledMcpServers . ["claude-sessions"])))))
      (should-not (claude-code-ide-transcript-session-server-p 'claude work))
      (should (claude-code-ide-transcript-session-server-p
               'claude (expand-file-name "cci-test-elsewhere" home))))))

(ert-deftest claude-code-ide-test-transcript-codex-server-read-errors ()
  "A config.toml that cannot be read gives nil, not an error."
  (claude-code-ide-transcript-tests--with-dir home
    (let ((config (expand-file-name "codex-home/config.toml" home))
          (claude-code-ide-handover-session-server "claude-sessions"))
      ;; A directory.
      (make-directory config t)
      (should-not (claude-code-ide-transcript-session-server-p 'codex))
      (delete-directory config)
      ;; An error during the read.
      (claude-code-ide-transcript-tests--write config "[mcp_servers.claude-sessions]\n")
      (should (claude-code-ide-transcript-session-server-p 'codex))
      (cl-letf (((symbol-function 'insert-file-contents)
                 (lambda (&rest _) (error "cci-test read error"))))
        (should-not (claude-code-ide-transcript-session-server-p 'codex))))))

(ert-deftest claude-code-ide-test-transcript-codex-server-toml-forms ()
  "The TOML reader finds the server in each form, and an unknown form gives nil."
  (claude-code-ide-transcript-tests--with-dir home
    (let ((config (expand-file-name "codex-home/config.toml" home))
          (claude-code-ide-handover-session-server "claude-sessions"))
      (dolist (case
               '(;; [mcp_servers] with an inline table.
                 ("[mcp_servers]\nclaude-sessions = { command = \"x\", args = [\"a\"] }\n" . t)
                 ("[mcp_servers]\n\"claude-sessions\" = { command = 'x' }\n" . t)
                 ;; Dotted keys.
                 ("mcp_servers.claude-sessions.command = \"x\"\n" . t)
                 ("[mcp_servers]\nclaude-sessions.command = \"x\"\n" . t)
                 ;; enabled = false in an inline table, and as a dotted key.
                 ("[mcp_servers]\nclaude-sessions = { command = \"x\", enabled = false }\n" . nil)
                 ("mcp_servers.claude-sessions.command = \"x\"\nmcp_servers.claude-sessions.enabled = false\n" . nil)
                 ("[mcp_servers]\nclaude-sessions = { command = \"x\", enabled = true }\n" . t)
                 ;; A sub-table only.
                 ("[mcp_servers.claude-sessions.env]\nCCI_TEST = \"1\"\n" . t)
                 ;; Keys under other tables do not count.
                 ("[profiles.cci-test]\nmcp_servers.claude-sessions = { command = \"x\" }\n" . nil)
                 ("[profiles.cci-test.mcp_servers.claude-sessions]\ncommand = \"x\"\n" . nil)
                 ;; Other values around the server.
                 ("model = \"cci-test\" # comment\nnum = 5\nflag = true\nlist = [\n  \"a\", # c\n  \"b\",\n]\n\
text = \"\"\"\n[mcp_servers.claude-sessions]\n\"\"\"\n[[cci_test]]\nname = 'x'\n" . nil)
                 ("list = [\n  1,\n  2\n]\n[mcp_servers.claude-sessions]\ncommand = \"x\"  # c\n" . t)
                 ;; Unknown forms give nil.
                 ("[mcp_servers.claude-sessions]\ncommand = @cci-test\n" . nil)
                 ("[mcp_servers.claude-sessions\ncommand = \"x\"\n" . nil)
                 ("[mcp_servers.claude-sessions]\ncommand = \"x\" extra\n" . nil)
                 ("[mcp_servers.claude-sessions]\ncommand = \"never closed\n" . nil)))
        (claude-code-ide-transcript-tests--write config (car case))
        (should (eq (and (claude-code-ide-transcript-session-server-p 'codex) t) (cdr case)))))))

(ert-deftest claude-code-ide-test-transcript-detection-cannot-fail-document ()
  "An error in the detection gives a document with file references only."
  (claude-code-ide-transcript-tests--with-repo dir
    (cl-letf (((symbol-function 'claude-code-ide-transcript-session-server-p)
               (lambda (&rest _) (error "cci-test detection error"))))
      (let ((doc (claude-code-ide-transcript-tests--chain-document dir)))
        (should (string-search "## Source sessions" doc))
        (should-not (string-search "mcp__" doc))))))

(ert-deftest claude-code-ide-test-transcript-end-record-after-growth ()
  "The end record is the line of the last turn that the read used.
Records that the file got later, and that give no turn, do not move
it.  An :end-record of the leg wins."
  (claude-code-ide-transcript-tests--with-dir dir
    (let ((file (expand-file-name "cci-test-grown.jsonl" dir)))
      (copy-file (claude-code-ide-transcript-tests--fixture "claude-leg3.jsonl") file)
      ;; After the handover, the file gets records without turns.
      (with-temp-buffer
        (dotimes (_ 5)
          (insert "{\"type\":\"attachment\",\"sessionId\":\"cci-test\"}\n"))
        (append-to-file (point-min) (point-max) file))
      (let ((refs (claude-code-ide-transcript-tests--references
                   (claude-code-ide-transcript-handover-document
                    :source (list :provider 'claude :transcript file :worktree dir)))))
        (should (string-search "at record 8 (line 8 of the file)" refs)))
      (let ((refs (claude-code-ide-transcript-tests--references
                   (claude-code-ide-transcript-handover-document
                    :source (list :provider 'claude :transcript file :worktree dir
                                  :end-record 6)))))
        (should (string-search "at record 6 (line 6 of the file)" refs))))))

(ert-deftest claude-code-ide-test-transcript-leg-without-provider ()
  "A leg without :provider uses the format of its transcript, also for the server."
  (claude-code-ide-transcript-tests--with-dir dir
    (let* ((doc (claude-code-ide-transcript-handover-document
                 :source (list :worktree dir
                               :transcript (claude-code-ide-transcript-tests--fixture
                                            "claude-leg1.jsonl"))
                 :target-provider 'claude :session-server t))
           (refs (claude-code-ide-transcript-tests--references doc)))
      (should (string-search "### Leg 1: claude (the source" refs))
      (should (string-search "- Source: claude, conversation" doc))
      (should (string-search "(conversation_id cci-test-0000-0000-0000-000000000001)" refs)))))

(ert-deftest claude-code-ide-test-transcript-server-wording ()
  "The server instructions are a plain instruction, without a claim of consent."
  (claude-code-ide-transcript-tests--with-repo dir
    (let ((refs (claude-code-ide-transcript-tests--references
                 (claude-code-ide-transcript-tests--chain-document dir :session-server t))))
      (should (string-search "Read the source sessions with the claude-sessions tools when you need a detail:" refs))
      (should-not (string-search "explicit" refs))
      (should-not (string-search "The user asks" refs)))))

(ert-deftest claude-code-ide-test-transcript-reference-details ()
  "The Codex jq filter shows the legacy events, an unknown transcript says so,
and the unused tool list is gone."
  (claude-code-ide-transcript-tests--with-dir dir
    (let ((refs (claude-code-ide-transcript-tests--references
                 (claude-code-ide-transcript-handover-document
                  :source (list :provider 'codex :worktree dir
                                :transcript (claude-code-ide-transcript-tests--fixture
                                             "codex-legacy.jsonl"))
                  :chain (list (list :provider 'claude :native-id "cci-test-no-file"))))))
      (should (string-search ".payload.type==\"user_message\" or .payload.type==\"agent_message\"" refs))
      (should (string-search "(.payload.item // .payload.message)" refs))
      ;; The leg without a transcript.
      (should (string-search "- Transcript: unknown: no transcript is known for this leg" refs))
      (should (string-search "- Read it with: nothing: no transcript is known for this leg" refs))
      (should (= (claude-code-ide-transcript-tests--count "- Read it with: the file" refs) 1))))
  (should-not (boundp 'claude-code-ide-transcript--session-tools)))

(ert-deftest claude-code-ide-test-transcript-json-cache ()
  "With the cache of a call, each JSON file is parsed one time."
  (claude-code-ide-transcript-tests--with-dir home
    (let ((work (expand-file-name "cci-test-work" home))
          (parses 0)
          (real (symbol-function 'json-parse-buffer))
          (claude-code-ide-handover-session-server "claude-sessions"))
      (make-directory work t)
      (claude-code-ide-transcript-tests--json
       (expand-file-name ".claude.json" home)
       `((mcpServers (claude-sessions . ,claude-code-ide-transcript-tests--server))))
      (cl-letf (((symbol-function 'json-parse-buffer)
                 (lambda (&rest args) (setq parses (1+ parses)) (apply real args))))
        (let ((claude-code-ide-transcript--json-cache (make-hash-table :test 'equal)))
          (should (claude-code-ide-transcript-session-server-p 'claude work))
          (should (claude-code-ide-transcript-session-server-p 'claude work))
          (should (= parses 1)))
        ;; A changed file is parsed again.
        (let ((claude-code-ide-transcript--json-cache (make-hash-table :test 'equal)))
          (claude-code-ide-transcript-session-server-p 'claude work)
          (claude-code-ide-transcript-tests--json
           (expand-file-name ".claude.json" home)
           `((mcpServers (cci-test-other . ,claude-code-ide-transcript-tests--server))
             (cci-test-padding . "changed size")))
          (should-not (claude-code-ide-transcript-session-server-p 'claude work))
          (should (= parses 3)))))))

(provide 'claude-code-ide-transcript-tests)

;;; claude-code-ide-transcript-tests.el ends here
