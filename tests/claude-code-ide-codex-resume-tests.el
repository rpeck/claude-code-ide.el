;;; claude-code-ide-codex-resume-tests.el --- Tests for the resume of saved Codex conversations  -*- lexical-binding: t; -*-

;; This file is not part of GNU Emacs.

;;; Commentary:

;; Tests for `claude-code-ide-codex-resume': the list of saved Codex
;; conversations, the resume by native ID in the saved folder, a pasted
;; ID or name, the entries for all folders and for the Codex picker, the
;; generic resume with Codex, and the rows of the Codex picker.  Each
;; test uses a temporary CODEX_HOME with synthetic rollouts.  No test
;; runs Codex.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'json)
(require 'claude-code-ide)
(require 'claude-code-ide-codex)
(require 'claude-code-ide-transcript)
(require 'claude-code-ide-codex-tests)

(defun claude-code-ide-codex-resume-tests--saved (home time id cwd &optional mtime source
                                                        meta-id)
  "Write a rollout of ID under HOME at TIME, with the session record of CWD.
Its modification time becomes MTIME, else TIME.  SOURCE is the source
of the record, \"cli\" by default.  The record holds META-ID, else ID.
Return the file."
  (let ((file (claude-code-ide-codex-tests--rollout
               home time id
               (list (json-encode `((type . "session_meta")
                                    (payload . ((id . ,(or meta-id id)) (cwd . ,cwd)
                                                (timestamp . "x") (source . ,(or source "cli"))))))
                     "{\"type\":\"event_msg\",\"payload\":{\"type\":\"task_started\"}}"))))
    (set-file-times file (or mtime time))
    file))

(defmacro claude-code-ide-codex-resume-tests--with-saved (&rest body)
  "Run BODY with a Codex home of saved conversations and a project.
BODY sees `home', `project' (a folder name), `sub' (a folder inside
it), `other' (another folder), `t0', and the IDs `a' (project, named),
`b' (sub, first prompt in the history) and `c' (other).  Newest
first, they are a, c, b."
  (declare (indent 0))
  `(claude-code-ide-codex-tests--with-home
     (let* ((project (file-name-as-directory (make-temp-file "cci-test-proj-" t)))
            (sub (expand-file-name "sub" project))
            (other (file-name-as-directory (make-temp-file "cci-test-other-" t)))
            (t0 (claude-code-ide-codex-tests--days-ago 3))
            (a (claude-code-ide-codex-tests--uuid7 t0))
            (b (claude-code-ide-codex-tests--uuid7 (+ t0 60)))
            (c (claude-code-ide-codex-tests--uuid7 (+ t0 120))))
       (ignore a b c sub other t0)
       (unwind-protect
           (progn
             (make-directory sub)
             (claude-code-ide-codex-resume-tests--saved
              home t0 a (directory-file-name project) (+ t0 500))
             (claude-code-ide-codex-resume-tests--saved home (+ t0 60) b sub (+ t0 300))
             (claude-code-ide-codex-resume-tests--saved
              home (+ t0 120) c (directory-file-name other) (+ t0 400))
             ;; A resume of A on a later day wrote a second file of A
             (claude-code-ide-codex-resume-tests--saved
              home (+ t0 86400) a (directory-file-name project) (+ t0 200))
             ;; The newest file has no session record on its first line
             (set-file-times (claude-code-ide-codex-tests--rollout
                              home (+ t0 10) (claude-code-ide-codex-tests--uuid7 (+ t0 10))
                              '("{\"type\":\"event_msg\"}"))
                             (+ t0 600))
             ;; Runs that are no conversation of the user: `codex exec' and a subagent
             (claude-code-ide-codex-resume-tests--saved
              home (+ t0 20) (claude-code-ide-codex-tests--uuid7 (+ t0 20))
              (directory-file-name project) (+ t0 560) "exec")
             (claude-code-ide-codex-resume-tests--saved
              home (+ t0 30) (claude-code-ide-codex-tests--uuid7 (+ t0 30))
              (directory-file-name project) (+ t0 550) '((subagent . "review")))
             (write-region
              (concat (format "{\"id\":\"%s\",\"thread_name\":\"cci-test old\",\"updated_at\":\"x\"}\n" a)
                      (format "{\"id\":\"%s\",\"thread_name\":\"cci-test named\",\"updated_at\":\"x\"}\n" a)
                      ;; A later empty name removes the name of B
                      (format "{\"id\":\"%s\",\"thread_name\":\"cci-test b\",\"updated_at\":\"x\"}\n" b)
                      (format "{\"id\":\"%s\",\"thread_name\":\"\",\"updated_at\":\"x\"}\n" b))
              nil (expand-file-name "session_index.jsonl" home) nil 'silent)
             (write-region
              (concat (format "{\"session_id\":\"%s\",\"ts\":1,\"text\":\"cci-test first\\nprompt\"}\n" b)
                      (format "{\"session_id\":\"%s\",\"ts\":2,\"text\":\"cci-test later\"}\n" b)
                      (format "{\"session_id\":\"%s\",\"ts\":3,\"text\":\"cci-test of a\"}\n" a))
              nil (expand-file-name "history.jsonl" home) nil 'silent)
             ,@body)
         (delete-directory project t)
         (delete-directory other t)))))

(defun claude-code-ide-codex-resume-tests--ids (conversations)
  "Return the IDs of CONVERSATIONS."
  (mapcar (lambda (conversation) (plist-get conversation :id)) conversations))

(ert-deftest claude-code-ide-test-codex-saved-conversations ()
  "The saved conversations: newest first, one entry for each ID, the project or all folders."
  (claude-code-ide-codex-resume-tests--with-saved
    (let ((list (claude-code-ide-codex--saved-conversations project nil)))
      ;; The project and its subfolders.  The file without a session
      ;; record, the exec run and the subagent are left out.
      (should (equal (claude-code-ide-codex-resume-tests--ids list) (list a b)))
      ;; The last name in the index wins over the history
      (should (equal (plist-get (car list) :title) "cci-test named"))
      ;; Without a name: the first prompt of the history
      (should (equal (plist-get (cadr list) :title) "cci-test first\nprompt"))
      (should (equal (plist-get (cadr list) :cwd) sub))
      ;; The time is that of the newest file of the conversation
      (should (= (float-time (plist-get (car list) :time)) (+ t0 500))))
    (should (equal (claude-code-ide-codex-resume-tests--ids
                    (claude-code-ide-codex--saved-conversations project t))
                   (list a c b)))
    ;; Only the newest files are read
    (let ((claude-code-ide-codex-resume-list-limit 5))
      (should (equal (claude-code-ide-codex-resume-tests--ids
                      (claude-code-ide-codex--saved-conversations project t))
                     (list a c))))))

(ert-deftest claude-code-ide-test-codex-meta-reads-a-bounded-start ()
  "With BYTES, the session record is read from the first BYTES of a rollout only."
  (claude-code-ide-codex-tests--with-home
    (let* ((time (claude-code-ide-codex-tests--days-ago 1))
           (id (claude-code-ide-codex-tests--uuid7 time))
           (file (claude-code-ide-codex-resume-tests--saved home time id "/tmp/cci-test-cwd")))
      (should (equal (plist-get (claude-code-ide-transcript-codex-meta file) :id) id))
      (should (equal (plist-get (claude-code-ide-transcript-codex-meta file 4096) :cwd)
                     "/tmp/cci-test-cwd"))
      (should-not (claude-code-ide-transcript-codex-meta file 20)))))

(defmacro claude-code-ide-codex-resume-tests--with-resume (choices &rest body)
  "Run BODY with stubs for a resume from the list.
CHOICES are the answers of `completing-read', in order: a string, or a
function of the candidates that returns one.  BODY sees `resumed' (the
arguments of each `claude-code-ide-control-resume' call), `asked' (the
questions of `y-or-n-p', which returns `answer'), `reads' (the
candidates of each read), `started' (the calls of
`claude-code-ide--start-session'), `result' (what the resume
returns) and `named' (the folders of each instance name question,
whose answer is \"cci-test-name\").  The current provider is kept in a
file of `home'."
  (declare (indent 1))
  `(let ((choices ,choices)
         (resumed nil) (asked nil) (reads nil) (started nil) (answer t) (named nil)
         (result '(:status ok))
         (claude-code-ide--current-provider nil)
         (claude-code-ide--current-provider-read t)
         (claude-code-ide-provider-file (expand-file-name "provider" home)))
     (cl-letf (((symbol-function 'claude-code-ide--get-working-directory) (lambda () project))
               ((symbol-function 'completing-read)
                (lambda (_prompt collection &rest _)
                  (let ((candidates (all-completions "" collection))
                        (choice (pop choices)))
                    (push candidates reads)
                    (if (functionp choice) (funcall choice candidates) choice))))
               ((symbol-function 'y-or-n-p) (lambda (question) (push question asked) answer))
               ((symbol-function 'claude-code-ide--read-instance-name)
                (lambda (dir &rest _) (push dir named) "cci-test-name"))
               ((symbol-function 'claude-code-ide-control-resume)
                (lambda (&rest args) (push args resumed) result))
               ((symbol-function 'claude-code-ide--start-session)
                (lambda (&rest args) (push (cons claude-code-ide-default-provider args) started))))
       ,@body)))

(defun claude-code-ide-codex-resume-tests--pick (id)
  "Return a choice function that picks the candidate with ID."
  (lambda (candidates) (cl-find-if (lambda (candidate) (string-search id candidate)) candidates)))

(ert-deftest claude-code-ide-test-codex-resume-from-list ()
  "A conversation of the list resumes by its native ID in its own folder."
  (claude-code-ide-codex-resume-tests--with-saved
    (claude-code-ide-codex-resume-tests--with-resume
        (list (claude-code-ide-codex-resume-tests--pick a))
      (claude-code-ide-codex-resume)
      ;; The list: the project's conversations newest first, then the two entries
      (let ((candidates (car reads)))
        (should (= (length candidates) 4))
        (should (string-search a (nth 0 candidates)))
        (should (string-search "cci-test named" (nth 0 candidates)))
        (should (string-search b (nth 1 candidates)))
        ;; One line for each conversation
        (should (string-search "cci-test first prompt" (nth 1 candidates)))
        (should-not (cl-some (lambda (candidate) (string-search c candidate)) candidates)))
      (should-not asked)
      (should (= (length resumed) 1))
      (let ((args (cdar resumed)))
        (should (equal (plist-get args :native-id) a))
        (should (equal (file-name-as-directory (plist-get args :directory)) project))
        (should (eq (plist-get args :provider) 'codex))
        (should (plist-get args :interactive)))
      (should (eq (claude-code-ide-current-provider) 'codex)))))

(ert-deftest claude-code-ide-test-codex-resume-folder-checks ()
  "Another folder asks first; a folder that is gone and a refused resume are errors."
  (claude-code-ide-codex-resume-tests--with-saved
    ;; A subfolder of the project is another folder: the user is asked
    (claude-code-ide-codex-resume-tests--with-resume
        (list (claude-code-ide-codex-resume-tests--pick b))
      (setq answer nil)
      (should-error (claude-code-ide-codex-resume) :type 'user-error)
      (should (= (length asked) 1))
      (should (string-search "sub" (car asked)))
      (should-not resumed))
    (claude-code-ide-codex-resume-tests--with-resume
        (list (claude-code-ide-codex-resume-tests--pick b))
      (claude-code-ide-codex-resume)
      (should (equal (plist-get (cdar resumed) :directory) sub)))
    ;; A folder that no longer exists
    (delete-directory other t)
    (claude-code-ide-codex-resume-tests--with-resume
        (list (claude-code-ide-codex-resume-tests--pick c))
      (let ((err (should-error (claude-code-ide-codex-resume t) :type 'user-error)))
        (should (string-search (directory-file-name other) (cadr err))))
      (should-not asked)
      (should-not resumed))
    ;; A refused resume, for example of a conversation that a live instance runs
    (claude-code-ide-codex-resume-tests--with-resume
        (list (claude-code-ide-codex-resume-tests--pick a))
      (setq result '(:status error :reason native-id-running
                             :message "The instance cci-test-x runs the conversation"))
      (let ((err (should-error (claude-code-ide-codex-resume) :type 'user-error)))
        (should (string-search "cci-test-x" (cadr err)))))
    ;; A relative CODEX_HOME names another home in another folder
    (claude-code-ide-codex-resume-tests--with-resume
        (list (claude-code-ide-codex-resume-tests--pick b) (claude-code-ide-codex-resume-tests--pick a))
      (let ((process-environment (cons "CODEX_HOME=cci-test-rel" process-environment)))
        (let ((err (should-error (claude-code-ide-codex--resume-conversation
                                  (list :id b :cwd sub) project)
                                 :type 'user-error)))
          (should (string-search "CODEX_HOME" (cadr err))))
        (should-not resumed)
        ;; In the project folder itself, the home is the same
        (claude-code-ide-codex--resume-conversation (list :id a :cwd (directory-file-name project))
                                                    project)
        (should (= (length resumed) 1))))))

(ert-deftest claude-code-ide-test-codex-resume-instance-name ()
  "The resume asks for an instance name as a start does: with C-u, or when the folder has instances."
  (claude-code-ide-codex-resume-tests--with-saved
    (claude-code-ide-codex-resume-tests--with-resume
        (list (claude-code-ide-codex-resume-tests--pick a))
      (claude-code-ide-codex-resume)
      (should-not named)
      (should-not (plist-get (cdar resumed) :name)))
    (claude-code-ide-codex-resume-tests--with-resume
        (list (claude-code-ide-codex-resume-tests--pick a))
      (let ((current-prefix-arg '(4)))
        (claude-code-ide-codex-resume t))
      (should (equal (mapcar #'file-name-as-directory named) (list project)))
      (should (equal (plist-get (cdar resumed) :name) "cci-test-name")))
    (claude-code-ide-codex-resume-tests--with-resume
        (list (claude-code-ide-codex-resume-tests--pick a))
      (cl-letf (((symbol-function 'claude-code-ide-mcp--sessions-for-project)
                 (lambda (dir) (and (file-equal-p dir project) '(session)))))
        (claude-code-ide-codex-resume))
      (should (equal (plist-get (cdar resumed) :name) "cci-test-name")))))

(ert-deftest claude-code-ide-test-codex-resume-checks-the-record-id ()
  "A pasted ID resumes only when the session record of its rollout has that ID."
  (claude-code-ide-codex-resume-tests--with-saved
    (let ((d (claude-code-ide-codex-tests--uuid7 (+ t0 900))))
      (claude-code-ide-codex-resume-tests--saved home (+ t0 900) d (directory-file-name project)
                                                 nil nil a)
      (claude-code-ide-codex-resume-tests--with-resume (list d)
        (should-error (claude-code-ide-codex-resume) :type 'user-error)
        (should-not resumed)))))

(ert-deftest claude-code-ide-test-codex-resume-typed-id-name-and-entries ()
  "A pasted ID or name resumes; the two entries open all folders or the Codex picker."
  (claude-code-ide-codex-resume-tests--with-saved
    ;; An ID of another folder, in upper case
    (claude-code-ide-codex-resume-tests--with-resume (list (upcase c))
      (claude-code-ide-codex-resume)
      (should (equal (plist-get (cdar resumed) :native-id) c))
      (should (equal (file-name-as-directory (plist-get (cdar resumed) :directory)) other))
      (should (= (length asked) 1)))
    ;; A name of the session index
    (claude-code-ide-codex-resume-tests--with-resume (list " cci-test named ")
      (claude-code-ide-codex-resume)
      (should (equal (plist-get (cdar resumed) :native-id) a)))
    ;; Text that is no saved conversation
    (claude-code-ide-codex-resume-tests--with-resume (list "cci-test nothing")
      (should-error (claude-code-ide-codex-resume) :type 'user-error)
      (should-not resumed))
    ;; All folders: from the entry, and with a prefix argument
    (claude-code-ide-codex-resume-tests--with-resume
        (list claude-code-ide-codex--all-folders-entry
              (claude-code-ide-codex-resume-tests--pick c))
      (claude-code-ide-codex-resume)
      (should (= (length reads) 2))
      (should (cl-some (lambda (candidate) (string-search c candidate)) (car reads)))
      (should-not (member claude-code-ide-codex--all-folders-entry (car reads)))
      (should (equal (plist-get (cdar resumed) :native-id) c)))
    (claude-code-ide-codex-resume-tests--with-resume
        (list (claude-code-ide-codex-resume-tests--pick c))
      (claude-code-ide-codex-resume t)
      (should (= (length reads) 1))
      (should (equal (plist-get (cdar resumed) :native-id) c)))
    ;; The Codex picker: a start in the project with the resume flag
    (claude-code-ide-codex-resume-tests--with-resume
        (list claude-code-ide-codex--picker-entry)
      (claude-code-ide-codex-resume)
      (should-not resumed)
      (should (equal started '((codex nil t nil t))))
      (should (eq (claude-code-ide-current-provider) 'codex)))))

(ert-deftest claude-code-ide-test-codex-resume-empty-list ()
  "A project without saved conversations says so, and offers the two entries."
  (claude-code-ide-codex-tests--with-home
    (let ((project (file-name-as-directory (make-temp-file "cci-test-proj-" t)))
          (prompt nil)
          (candidates nil))
      (unwind-protect
          (cl-letf (((symbol-function 'claude-code-ide--get-working-directory) (lambda () project))
                    ((symbol-function 'completing-read)
                     (lambda (text collection &rest _)
                       (setq prompt text
                             candidates (all-completions "" collection))
                       "")))
            (should-error (claude-code-ide-codex-resume) :type 'user-error)
            (should (equal candidates (list claude-code-ide-codex--all-folders-entry
                                            claude-code-ide-codex--picker-entry)))
            (should (string-search
                     (format "none of this project in the newest %d"
                             claude-code-ide-codex-resume-list-limit)
                     prompt)))
        (delete-directory project t)))))

(ert-deftest claude-code-ide-test-codex-generic-resume-uses-the-list ()
  "`claude-code-ide-resume' with Codex as the current provider opens the list."
  (let ((claude-code-ide--current-provider 'codex)
        (claude-code-ide--current-provider-read t)
        (listed nil)
        (started nil))
    (cl-letf (((symbol-function 'claude-code-ide-codex-resume)
               (lambda (&optional all) (push all listed)))
              ((symbol-function 'claude-code-ide--start-session)
               (lambda (&rest args) (push args started))))
      (claude-code-ide-resume)
      (should (equal listed '(nil)))
      (should-not started)
      ;; A continue is no resume from the list
      (claude-code-ide-continue)
      (should (= (length started) 1))
      ;; Claude Code keeps its own picker
      (setq claude-code-ide--current-provider 'claude)
      (claude-code-ide-resume)
      (should (eq (nth 1 (car started)) t))
      (should (equal listed '(nil))))))

(ert-deftest claude-code-ide-test-codex-picker-gets-rows ()
  "A start of the Codex picker gets a window of at least the minimum rows."
  (let* ((buffer (get-buffer-create "*cci-test-codex-picker*"))
         (session (make-claude-code-ide-mcp-session :buffer buffer))
         (synced 0)
         (picker (claude-code-ide-start-spec-create :provider 'codex :resume t))
         (by-id (claude-code-ide-start-spec-create :provider 'codex :resume t :resume-id "x"))
         (latest (claude-code-ide-start-spec-create :provider 'codex :continue t)))
    (unwind-protect
        (save-window-excursion
          (delete-other-windows)
          (let ((window (split-window nil (- (window-total-height) 5))))
            (set-window-buffer window buffer)
            ;; A top or bottom side window keeps its height
            (window-preserve-size window nil t)
            (cl-letf (((symbol-function 'claude-code-ide--sync-all-session-windows)
                       (lambda () (cl-incf synced))))
              (let ((claude-code-ide-codex-picker-min-rows 12))
                (claude-code-ide-codex--fit-picker session by-id)
                (claude-code-ide-codex--fit-picker session latest)
                (should (< (window-body-height window) 8))
                (should (= synced 0))
                (claude-code-ide-codex--fit-picker session picker))
              (should (>= (window-body-height window) 12))
              (should (= synced 1)))))
      (kill-buffer buffer))
    (should (memq #'claude-code-ide-codex--fit-picker claude-code-ide-session-start-functions))))

(provide 'claude-code-ide-codex-resume-tests)

;;; claude-code-ide-codex-resume-tests.el ends here
