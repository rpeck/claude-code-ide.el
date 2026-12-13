;;; claude-code-ide-screen.el --- The screen of a terminal buffer  -*- lexical-binding: t; -*-

;; Copyright (C) 2025

;; Author: Raymond Peck
;; Keywords: ai, claude, tools

;; This file is not part of GNU Emacs.

;; This program is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.

;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; The screen of the terminal buffer of a CLI: its windows on a display,
;; its size from the terminal backend (vterm, eat, ghostel) or from the
;; windows, and its text.  Nothing here depends on the CLI, so the
;; screen reads of every provider use it: the dialog scan and the status
;; events of Codex, and the draft read of a handover source.

;;; Code:

(require 'cl-lib)

(defvar claude-code-ide-screen--fallback-lines 50
  "Lines of a terminal screen when no window shows the terminal buffer.")

(defun claude-code-ide-screen--display-frame-p (frame)
  "Return non-nil when FRAME is on a display, visible or not.
The initial frame of a daemon, and the frame of batch Emacs, are on the
terminal \"initial_terminal\": they show nothing to anybody.  That
frame says that it is visible, so `frame-visible-p' cannot tell."
  (and (frame-live-p frame)
       (not (equal (terminal-name (frame-terminal frame)) "initial_terminal"))))

(defun claude-code-ide-screen--display-windows (buffer)
  "Return the windows of BUFFER on frames of a display, visible or not.
See `claude-code-ide-screen--display-frame-p'."
  (and (buffer-live-p buffer)
       (cl-remove-if-not (lambda (window)
                           (claude-code-ide-screen--display-frame-p (window-frame window)))
                         (get-buffer-window-list buffer nil t))))

(defun claude-code-ide-screen-window (buffer)
  "Return a window of BUFFER on a frame of a display, or nil.
A frame that is not visible counts: the terminal keeps the size of its
window.  See `claude-code-ide-screen-whole-p' for when a read of
the screen sees all of it."
  (car (claude-code-ide-screen--display-windows buffer)))

(defun claude-code-ide-screen--terminal-lines (buffer)
  "Return the number of lines of the terminal screen of BUFFER, or nil.
eat gives its terminal size (`eat-term-size' of `eat-terminal'), and
ghostel its rows (`ghostel--term-rows').  vterm keeps its size in its
module, so it gives nil."
  (with-current-buffer buffer
    (let ((lines (cond
                  ((and (local-variable-p 'eat-terminal) (fboundp 'eat-term-size))
                   (cdr-safe (ignore-errors
                               (funcall 'eat-term-size (buffer-local-value 'eat-terminal buffer)))))
                  ((local-variable-p 'ghostel--term-rows)
                   (buffer-local-value 'ghostel--term-rows buffer)))))
      (and (integerp lines) (> lines 0) lines))))

(defun claude-code-ide-screen--size-function (buffer)
  "Return the value of `window-adjust-process-window-size-function' in BUFFER."
  (buffer-local-value 'window-adjust-process-window-size-function buffer))

(defun claude-code-ide-screen--known-size-function-p (buffer)
  "Return non-nil when BUFFER sizes its terminal by the smallest or largest window."
  (memq (claude-code-ide-screen--size-function buffer)
        '(window-adjust-process-window-size-smallest
          window-adjust-process-window-size-largest)))

(defun claude-code-ide-screen--window-lines (windows)
  "Return the terminal height that the WINDOWS of a terminal give it, or nil.
Emacs sizes the terminal with `window-adjust-process-window-size-function'
of the buffer: the smallest window by default, the largest with
`window-adjust-process-window-size-largest'.  Another function counts
as the smallest."
  (when windows
    (let ((heights (mapcar #'window-body-height windows)))
      (apply (if (eq (claude-code-ide-screen--size-function (window-buffer (car windows)))
                     #'window-adjust-process-window-size-largest)
                 #'max
               #'min)
             heights))))

(defun claude-code-ide-screen-whole-p (buffer)
  "Return non-nil when a read of BUFFER sees the whole terminal screen.
That needs a window of a display (`claude-code-ide-screen-window'),
and a sure size of the screen: the size that the backend gives
\(`claude-code-ide-screen--terminal-lines'), else one height of all the
windows of a display.  Windows of other heights, without a size of the
backend, make the size unsure: the read can cover another part than
the terminal screen.  So does a `window-adjust-process-window-size-function'
other than the smallest or the largest: it can give the terminal more
lines than the windows have."
  (let ((windows (claude-code-ide-screen--display-windows buffer)))
    (and windows
         (or (claude-code-ide-screen--terminal-lines buffer)
             (and (claude-code-ide-screen--known-size-function-p buffer)
                  (null (cdr (delete-dups (mapcar #'window-body-height windows))))))
         t)))

(defun claude-code-ide-screen-text (buffer)
  "Return the text of the terminal screen of BUFFER.
The screen is the last lines of the buffer: as many as the terminal has
when the backend says it (`claude-code-ide-screen--terminal-lines'),
else as many as the windows of a display give the terminal
\(`claude-code-ide-screen--window-lines'), else
`claude-code-ide-screen--fallback-lines'."
  (with-current-buffer buffer
    (let ((lines (or (claude-code-ide-screen--terminal-lines buffer)
                     (claude-code-ide-screen--window-lines
                      (claude-code-ide-screen--display-windows buffer))
                     claude-code-ide-screen--fallback-lines)))
      (save-excursion
        (goto-char (point-max))
        ;; Trailing empty lines of the buffer are part of the screen
        (forward-line (- 1 lines))
        (buffer-substring-no-properties (line-beginning-position) (point-max))))))

(provide 'claude-code-ide-screen)

;;; claude-code-ide-screen.el ends here
