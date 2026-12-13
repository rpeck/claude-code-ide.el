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
          (cl-letf (((symbol-function 'claude-code-ide--sync-terminal-dimensions) #'ignore)
                    ((symbol-function 'frame-list) (lambda () (list (selected-frame)))))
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
             (select-window (get-buffer-window focus))
             (tab-bar-new-tab)
             (claude-code-ide--strip-new-tab-claude-windows)
             (should (= 1 (length (window-list))))
             (claude-code-ide-set-side-window-scope 'single)
             (tab-bar-select-tab 1)
             (should (= 2 (length (window-list))))
             (should (eq focus (window-buffer (selected-window))))
             (claude-code-ide-set-side-window-scope 'project)
             (should (= 3 (length (window-list))))
             (tab-bar-select-tab 2)
             (should (= 1 (length (window-list))))
             (tab-bar-select-tab 1)
             (should (= 3 (length (window-list)))))
         (set-frame-parameter nil 'tabs tabs))))))

(provide 'claude-code-ide-side-window-tests)
;;; claude-code-ide-side-window-tests.el ends here
