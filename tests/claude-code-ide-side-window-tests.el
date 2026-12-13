;;; claude-code-ide-side-window-tests.el --- Session layout tests -*- lexical-binding: t; -*-

;; This file is not part of GNU Emacs.

;;; Commentary:

;; Exercise layout changes with real Emacs windows and synthetic sessions.
;; Terminal processes and external services are not needed.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'claude-code-ide)
(require 'tab-bar)

(declare-function claude-code-ide-tests--make-session "claude-code-ide-tests")

(defvar claude-code-ide-side-window-tests--other-frames nil
  "Frames that the panel helper lists after the frame of the test.")

(defun claude-code-ide-side-window-tests--call-with-panel (function)
  "Call FUNCTION with three sessions: two of project A, one of B."
  (let ((claude-code-ide-mcp--sessions (make-hash-table :test 'equal))
        (claude-code-ide-side-window-scope 'all)
        (claude-code-ide-use-side-window t)
        (claude-code-ide-window-side 'right)
        (claude-code-ide-window-width 24)
        (claude-code-ide-focus-on-open nil)
        (claude-code-ide--last-accessed-buffer nil)
        (claude-code-ide--swapping-side-windows t)
        (window-sides-slots '(nil nil nil nil))
        buffers sessions)
    (unwind-protect
        (save-window-excursion
          (delete-other-windows)
          (cl-letf* ((frame (selected-frame))
                     ((symbol-function 'claude-code-ide--sync-terminal-dimensions) #'ignore)
                     ((symbol-function 'frame-list)
                      (lambda () (cons frame claude-code-ide-side-window-tests--other-frames))))
            (dolist (project '("/tmp/cci-layout-a/" "/tmp/cci-layout-a/" "/tmp/cci-layout-b/"))
              (let* ((buffer (generate-new-buffer "*cci-layout-test*"))
                     (slot (claude-code-ide--assign-window-slot project))
                     (session (claude-code-ide-tests--make-session
                               project :buffer buffer :window-slot slot)))
                (push buffer buffers)
                (push session sessions)
                (with-current-buffer buffer
                  (setq-local claude-code-ide--session session))))
            (funcall function (nreverse sessions))))
      (dolist (buffer buffers)
        (kill-buffer buffer)))))

(ert-deftest claude-code-ide-test-layout-live-transitions ()
  "Existing sessions collapse, expand by project, and expand across projects."
  (claude-code-ide-side-window-tests--call-with-panel
   (lambda (sessions)
     (let* ((one (nth 0 sessions))
            (two (nth 1 sessions))
            (other (nth 2 sessions))
            (focus (claude-code-ide-mcp-session-buffer two)))
       (dolist (session sessions)
         (claude-code-ide--display-buffer-in-side-window
          (claude-code-ide-mcp-session-buffer session)))
       (select-window (get-buffer-window focus))
       (setf (claude-code-ide-mcp-session-last-used one) 10
             (claude-code-ide-mcp-session-last-used two) 20
             (claude-code-ide-mcp-session-last-used other) 30)
       (claude-code-ide-set-side-window-scope 'single)
       (should (= 2 (length (window-list))))
       (should (eq focus (window-buffer (selected-window))))
       (should (cl-every (lambda (session)
                           (= 0 (claude-code-ide-mcp-session-window-slot session)))
                         sessions))
       (claude-code-ide-set-side-window-scope 'project)
       (should (= 3 (length (window-list))))
       (should (get-buffer-window (claude-code-ide-mcp-session-buffer one)))
       (should-not (get-buffer-window (claude-code-ide-mcp-session-buffer other)))
       (should (eq focus (window-buffer (selected-window))))
       (claude-code-ide-set-side-window-scope 'all)
       (should (= 4 (length (window-list))))
       (dolist (session sessions)
         (should (get-buffer-window (claude-code-ide-mcp-session-buffer session))))
       (should (eq focus (window-buffer (selected-window))))
       (should (equal '(10 20 30) (mapcar #'claude-code-ide-mcp-session-last-used sessions)))
       (should (= 3 (length (delete-dups
                             (mapcar #'claude-code-ide-mcp-session-window-slot sessions)))))))))

(ert-deftest claude-code-ide-test-layout-keeps-hidden-panel-and-editor ()
  "A hidden panel stays hidden, and an editor retains focus during a change."
  (claude-code-ide-side-window-tests--call-with-panel
   (lambda (sessions)
     (let ((main (selected-window)))
       (claude-code-ide-set-side-window-scope 'single)
       (should (= 1 (length (window-list))))
       (claude-code-ide--display-buffer-in-side-window
        (claude-code-ide-mcp-session-buffer (car sessions)))
       (claude-code-ide-set-side-window-scope 'all)
       (should (= 4 (length (window-list))))
       (should (eq main (selected-window)))))))

(ert-deftest claude-code-ide-test-layout-keeps-stopped-buffer-slot ()
  "A visible stopped buffer gets its own slot alongside running sessions."
  (claude-code-ide-side-window-tests--call-with-panel
   (lambda (sessions)
     (let ((copy (generate-new-buffer "*cci-layout-stopped*")))
       (unwind-protect
           (progn
             (with-current-buffer copy
               (setq-local claude-code-ide--stopped-project "/tmp/cci-layout-a/"
                           claude-code-ide--stopped-slot 3))
             (claude-code-ide--display-buffer-in-side-window
              (claude-code-ide-mcp-session-buffer (car sessions)))
             (claude-code-ide--display-buffer-in-side-window copy)
             (claude-code-ide-set-side-window-scope 'project)
             (should (get-buffer-window copy))
             (should (= 4 (length (window-list))))
             (should (= (buffer-local-value 'claude-code-ide--stopped-slot copy)
                        (window-parameter (get-buffer-window copy) 'window-slot))))
         (kill-buffer copy))))))

(ert-deftest claude-code-ide-test-layout-without-side-windows ()
  "The command accepts future layouts without changing regular windows."
  (claude-code-ide-side-window-tests--call-with-panel
   (lambda (_sessions)
     (let ((claude-code-ide-use-side-window nil)
           (main (selected-window)))
       (claude-code-ide-set-side-window-scope 'single)
       (should (eq claude-code-ide-side-window-scope 'single))
       (should (eq main (selected-window)))
       (should (= 1 (length (window-list))))
       (should-error (claude-code-ide-set-side-window-scope 'invalid) :type 'user-error)
       (should (eq claude-code-ide-side-window-scope 'single))))))

(ert-deftest claude-code-ide-test-layout-repairs-saved-tabs ()
  "Selecting a saved tab applies scope changes made while it was hidden."
  (claude-code-ide-side-window-tests--call-with-panel
   (lambda (sessions)
     (let ((tabs (frame-parameter nil 'tabs))
           (tab-bar-new-tab-choice t)
           (tab-bar-new-tab-to 'rightmost)
           (tab-bar-tab-post-open-functions nil)
           (focus (claude-code-ide-mcp-session-buffer (nth 1 sessions))))
       (unwind-protect
           (progn
             (set-frame-parameter nil 'tabs nil)
             (tab-bar-tabs)
             (dolist (session sessions)
               (claude-code-ide--display-buffer-in-side-window
                (claude-code-ide-mcp-session-buffer session)))
             ;; The new tab opens from the main window: Emacs 28's
             ;; `tab-bar-new-tab' splits the selected window, and a side
             ;; window cannot be split.  The focus is the last session used.
             (setq claude-code-ide--last-accessed-buffer focus)
             (select-window (window-main-window))
             (tab-bar-new-tab)
             (claude-code-ide--strip-new-tab-claude-windows)
             (should (= 1 (length (window-list))))
             (claude-code-ide-set-side-window-scope 'single)
             (tab-bar-select-tab 1)
             (should (= 2 (length (window-list))))
             (should (get-buffer-window focus))
             (should-not (window-parameter (selected-window) 'window-side))
             (claude-code-ide-set-side-window-scope 'project)
             (should (= 3 (length (window-list))))
             (tab-bar-select-tab 2)
             (should (= 1 (length (window-list))))
             (tab-bar-select-tab 1)
             (should (= 3 (length (window-list)))))
         (set-frame-parameter nil 'tabs tabs))))))

(ert-deftest claude-code-ide-test-layout-unload-removes-tab-advice ()
  "The unload function removes the tab advice and the load-time window
hook, so a tab or window selection after an unload finds no void
function, and the normal unload goes on.  `unload-feature' does not
clean a `-functions' hook itself."
  (unwind-protect
      (progn
        (should (advice-member-p #'claude-code-ide--apply-pending-side-window-layout
                                 'tab-bar-select-tab))
        (should (memq #'claude-code-ide--maybe-swap-side-windows
                      (default-value 'window-selection-change-functions)))
        (should-not (claude-code-ide-unload-function))
        (should-not (advice-member-p #'claude-code-ide--apply-pending-side-window-layout
                                     'tab-bar-select-tab))
        (should-not (memq #'claude-code-ide--maybe-swap-side-windows
                          (default-value 'window-selection-change-functions))))
    (advice-add 'tab-bar-select-tab :after
                #'claude-code-ide--apply-pending-side-window-layout)
    (add-hook 'window-selection-change-functions
              #'claude-code-ide--maybe-swap-side-windows)))

(defun claude-code-ide-side-window-tests--copy (project slot)
  "Return a new stopped buffer of PROJECT with SLOT."
  (let ((copy (generate-new-buffer "*cci-layout-stopped*")))
    (with-current-buffer copy
      (setq-local claude-code-ide--stopped-project project
                  claude-code-ide--stopped-slot slot))
    copy))

(defun claude-code-ide-side-window-tests--apply-pending ()
  "Mark the current tab as pending, and apply its layout."
  (tab-bar-tabs)
  (setf (alist-get 'claude-code-ide-layout-pending
                   (cdr (assq 'current-tab (frame-parameter nil 'tabs))))
        t)
  (claude-code-ide--apply-pending-side-window-layout))

(ert-deftest claude-code-ide-test-layout-pending-keeps-free-stopped-slot ()
  "A saved tab keeps the slot of a stopped buffer that no other window owner has.
Another frame can show the buffer in that slot."
  (claude-code-ide-side-window-tests--call-with-panel
   (lambda (sessions)
     (let ((tabs (frame-parameter nil 'tabs))
           ;; Project A has slots 0 and 1; the allocator gives 2
           (copy (claude-code-ide-side-window-tests--copy "/tmp/cci-layout-a/" 3)))
       (unwind-protect
           (progn
             (claude-code-ide--display-buffer-in-side-window
              (claude-code-ide-mcp-session-buffer (car sessions)))
             (claude-code-ide--display-buffer-in-side-window copy)
             (claude-code-ide-side-window-tests--apply-pending)
             (should (= 3 (buffer-local-value 'claude-code-ide--stopped-slot copy)))
             (should (= 3 (window-parameter (get-buffer-window copy) 'window-slot))))
         (set-frame-parameter nil 'tabs tabs)
         (kill-buffer copy))))))

(ert-deftest claude-code-ide-test-layout-pending-moves-stale-stopped-slot ()
  "A saved tab gives a new slot to a copy whose old slot does not fit the scope.
In `single' scope that is each slot but 0.  In `all' scope it is a slot
in the block of another project."
  (claude-code-ide-side-window-tests--call-with-panel
   (lambda (sessions)
     (pcase-dolist (`(,scope ,project ,old ,new)
                    '((all "/tmp/cci-layout-b/" 5 17)
                      (single "/tmp/cci-layout-a/" 3 0)))
       (let ((tabs (frame-parameter nil 'tabs))
             (claude-code-ide-side-window-scope scope)
             (copy (claude-code-ide-side-window-tests--copy project old)))
         (unwind-protect
             (progn
               (when (eq scope 'single)
                 (dolist (session sessions)
                   (setf (claude-code-ide-mcp-session-window-slot session) 0)))
               (claude-code-ide--display-buffer-in-side-window copy)
               (claude-code-ide-side-window-tests--apply-pending)
               (should (equal (list scope new)
                              (list scope (buffer-local-value
                                           'claude-code-ide--stopped-slot copy)))))
           (set-frame-parameter nil 'tabs tabs)
           (kill-buffer copy)))))))

(ert-deftest claude-code-ide-test-layout-pending-moves-slot-in-block-of-other-copy ()
  "In `all' scope, a copy's slot in the block of another project's visible
copy needs a change too, also when no instance of that project runs."
  (claude-code-ide-side-window-tests--call-with-panel
   (lambda (_sessions)
     (let ((tabs (frame-parameter nil 'tabs))
           ;; Project C owns block 32 through its copy; D's copy is stale there
           (other (claude-code-ide-side-window-tests--copy "/tmp/cci-layout-c/" 32))
           (copy (claude-code-ide-side-window-tests--copy "/tmp/cci-layout-d/" 33)))
       (unwind-protect
           (progn
             (claude-code-ide--display-buffer-in-side-window other)
             (claude-code-ide--display-buffer-in-side-window copy)
             (claude-code-ide-side-window-tests--apply-pending)
             (should (= 48 (buffer-local-value 'claude-code-ide--stopped-slot copy)))
             (should (= 32 (buffer-local-value 'claude-code-ide--stopped-slot other))))
         (set-frame-parameter nil 'tabs tabs)
         (kill-buffer other)
         (kill-buffer copy))))))

(ert-deftest claude-code-ide-test-layout-pending-moves-stopped-slot-in-every-frame ()
  "A stopped buffer whose slot a session took gets a new slot in each frame.
The test needs a graphic terminal for its second frame."
  (let ((terminal (when-let* ((graphic (cl-find-if (lambda (frame)
                                                     (frame-parameter frame 'window-system))
                                                   (frame-list))))
                    (frame-terminal graphic))))
    (skip-unless terminal)
    (let* ((here (make-frame `((terminal . ,terminal) (visibility . nil)
                               (name . "cci-test-layout-here"))))
           (other (make-frame `((terminal . ,terminal) (visibility . nil)
                                (name . "cci-test-layout-other"))))
           (claude-code-ide-side-window-tests--other-frames (list other)))
      (unwind-protect
          (with-selected-frame here
            (claude-code-ide-side-window-tests--call-with-panel
             (lambda (_sessions)
               (let ((tabs (frame-parameter nil 'tabs))
                     ;; Slot 1 is the slot of the second session of project A
                     (copy (claude-code-ide-side-window-tests--copy "/tmp/cci-layout-a/" 1)))
                 (unwind-protect
                     (progn
                       (with-selected-frame other
                         (claude-code-ide--display-buffer-in-side-window copy))
                       (claude-code-ide--display-buffer-in-side-window copy)
                       (claude-code-ide-side-window-tests--apply-pending)
                       (let ((slot (buffer-local-value 'claude-code-ide--stopped-slot copy)))
                         (should (= 2 slot))
                         (should (= slot (window-parameter (get-buffer-window copy) 'window-slot)))
                         (should (= slot (window-parameter (get-buffer-window copy other)
                                                           'window-slot)))))
                   (set-frame-parameter nil 'tabs tabs)
                   (kill-buffer copy))))))
        (delete-frame here t)
        (delete-frame other t)))))

(ert-deftest claude-code-ide-test-layout-keeps-window-view ()
  "A layout change keeps the start and the point of each session window.
A second window shows the buffer too, as another frame can: then Emacs
does not keep the view of the deleted window in the buffer."
  (claude-code-ide-side-window-tests--call-with-panel
   (lambda (sessions)
     (let ((buffer (claude-code-ide-mcp-session-buffer (car sessions)))
           start point)
       (with-current-buffer buffer
         (dotimes (i 300)
           (insert (format "line %d\n" i)))
         (goto-char (point-min)))
       (cl-flet ((side-window ()
                   (cl-find-if (lambda (window) (window-parameter window 'window-side))
                               (get-buffer-window-list buffer))))
         (set-window-buffer (selected-window) buffer)
         (dolist (session sessions)
           (claude-code-ide--display-buffer-in-side-window
            (claude-code-ide-mcp-session-buffer session)))
         (let ((window (side-window)))
           (with-current-buffer buffer
             (setq start (progn (goto-char (point-min)) (line-beginning-position 101))
                   point (line-beginning-position 121))
             (goto-char (point-min)))
           (set-window-start window start)
           (set-window-point window point))
         ;; The same scope rebuilds every window of the panel
         (claude-code-ide-set-side-window-scope 'all)
         (let ((window (side-window)))
           (should window)
           (should (= start (window-start window)))
           (should (= point (window-point window)))))))))

(ert-deftest claude-code-ide-test-layout-restores-state-after-display-error ()
  "An error in the rebuild restores the scope, the slots and the windows."
  (claude-code-ide-side-window-tests--call-with-panel
   (lambda (sessions)
     (let ((copy (claude-code-ide-side-window-tests--copy "/tmp/cci-layout-a/" 2)))
       (unwind-protect
           (cl-flet ((state ()
                       (list claude-code-ide-side-window-scope
                             (mapcar #'claude-code-ide-mcp-session-window-slot sessions)
                             (buffer-local-value 'claude-code-ide--stopped-slot copy)
                             (mapcar (lambda (window)
                                       (list window (window-buffer window)
                                             (window-parameter window 'window-slot)))
                                     (window-list)))))
             (dolist (session sessions)
               (claude-code-ide--display-buffer-in-side-window
                (claude-code-ide-mcp-session-buffer session)))
             (claude-code-ide--display-buffer-in-side-window copy)
             (let ((before (state))
                   (syncs 0))
               (should (= 5 (length (window-list))))
               (cl-letf (((symbol-function 'claude-code-ide--display-buffer-in-side-window)
                          (lambda (_buffer) (error "cci-test display error")))
                         ((symbol-function 'claude-code-ide--sync-all-session-windows)
                          (lambda () (cl-incf syncs))))
                 (should-error (claude-code-ide-set-side-window-scope 'single)))
               (should (equal before (state)))
               ;; The CLIs get the sizes of the restored windows again
               (should (> syncs 0))))
         (kill-buffer copy))))))

(ert-deftest claude-code-ide-test-layout-pending-restores-state-after-display-error ()
  "An error in the rebuild of a saved tab restores the slots, the windows,
and the mark of the tab."
  (claude-code-ide-side-window-tests--call-with-panel
   (lambda (sessions)
     (let ((tabs (frame-parameter nil 'tabs))
           ;; Slot 1 is the slot of the second session of project A
           (copy (claude-code-ide-side-window-tests--copy "/tmp/cci-layout-a/" 1)))
       (unwind-protect
           (cl-flet ((state ()
                       (list (buffer-local-value 'claude-code-ide--stopped-slot copy)
                             (mapcar (lambda (window)
                                       (list window (window-buffer window)
                                             (window-parameter window 'window-slot)))
                                     (window-list)))))
             (claude-code-ide--display-buffer-in-side-window
              (claude-code-ide-mcp-session-buffer (car sessions)))
             (claude-code-ide--display-buffer-in-side-window copy)
             (let ((before (state)))
               (cl-letf (((symbol-function 'claude-code-ide--display-buffer-in-side-window)
                          (lambda (_buffer) (error "cci-test display error"))))
                 (should-error (claude-code-ide-side-window-tests--apply-pending)))
               (should (equal before (state)))
               (should (alist-get 'claude-code-ide-layout-pending
                                  (cdr (assq 'current-tab (frame-parameter nil 'tabs)))))))
         (set-frame-parameter nil 'tabs tabs)
         (kill-buffer copy))))))

(provide 'claude-code-ide-side-window-tests)
;;; claude-code-ide-side-window-tests.el ends here
