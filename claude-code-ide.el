;;; claude-code-ide.el --- Claude Code integration for Emacs  -*- lexical-binding: t; -*-

;; Copyright (C) 2025

;; Author: Yoav Orot
;; Version: 0.3.0
;; Package-Requires: ((emacs "28.1") (websocket "1.12") (transient "0.9.0") (web-server "0.1.2"))
;; Keywords: ai, claude, code, assistant, mcp, websocket
;; URL: https://github.com/manzaltu/claude-code-ide.el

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

;; Claude Code IDE integration for Emacs provides seamless integration
;; with Claude Code CLI through the Model Context Protocol (MCP).
;; It supports file operations, diagnostics, and editor state management.
;;
;; This package starts a WebSocket server that Claude Code CLI connects to,
;; enabling real-time communication between Emacs and Claude.  It supports
;; multiple concurrent sessions per project.
;;
;; Features:
;; - Automatic IDE mode activation when starting Claude
;; - MCP WebSocket server for bidirectional communication
;; - Project-aware sessions with automatic working directory detection
;; - Clean session management with automatic cleanup on exit
;; - Selection and buffer state tracking
;; - Tool support for file operations, diagnostics, and more
;; - Emacs MCP tools for xref and project navigation
;;
;; Usage:
;; M-x claude-code-ide - Start Claude Code for current project
;; M-x claude-code-ide-continue - Continue most recent conversation in directory
;; M-x claude-code-ide-resume - Resume Claude Code with previous conversation
;; M-x claude-code-ide-stop - Stop Claude Code for current project
;; M-x claude-code-ide-switch-to-buffer - Switch to project's Claude buffer
;; M-x claude-code-ide-list-sessions - List and switch between all sessions
;; M-x claude-code-ide-check-status - Check CLI availability and version
;; M-x claude-code-ide-insert-at-mentioned - Send selected text to Claude
;;
;; Emacs MCP Tools:
;; To enable Emacs tools for Claude, add to your config:
;;   (claude-code-ide-emacs-tools-setup)

;;; Code:

(require 'cl-lib)
(require 'project)
(require 'claude-code-ide-debug)
(require 'claude-code-ide-provider)
(require 'claude-code-ide-instance)
(require 'claude-code-ide-mcp)
(require 'claude-code-ide-transient)
(require 'claude-code-ide-mcp-server)
(require 'claude-code-ide-emacs-tools)

;; External variable declarations
(defvar eat-terminal)
(defvar eat--synchronize-scroll-function)
(defvar vterm-shell)
(defvar vterm-environment)
(defvar eat-term-name)
(defvar vterm--process)
(defvar vterm-copy-mode)
(defvar ghostel-set-title-function)
(defvar ghostel-enable-title-tracking)
(defvar ghostel-kill-buffer-on-exit)
(defvar ghostel--term-cols)
(defvar ghostel--term-rows)
(defvar ghostel--process)
(defvar evil-ghostel-mode)
(defvar evil-ghostel--escape-mode)

;; External function declarations for vterm
(declare-function vterm "vterm" (&optional arg))
(declare-function vterm-send-string "vterm" (string))
(declare-function vterm-send-escape "vterm" ())
(declare-function vterm-send-return "vterm" ())
(declare-function vterm--window-adjust-process-window-size "vterm" (&optional frame))

;; External function declarations for eat
(declare-function eat-mode "eat" ())
(declare-function eat-exec "eat" (buffer name command startfile &rest switches))
(declare-function eat-term-send-string "eat" (terminal string))
(declare-function eat-term-display-cursor "eat" (terminal))
(declare-function eat--adjust-process-window-size "eat" (process windows))

;; External function declarations for ghostel
(declare-function ghostel-exec "ghostel" (buffer program &optional args))
(declare-function ghostel-send-string "ghostel" (string))
(declare-function ghostel--window-adjust-process-window-size "ghostel" (process windows))
(declare-function ghostel--adjust-size "ghostel" (window &optional force))

;; Process trees (claude-code-ide-process.el, an optional file)
(declare-function claude-code-ide-process-track "claude-code-ide-process" (instance process))
(declare-function claude-code-ide-process-untrack "claude-code-ide-process" (instance))
(declare-function claude-code-ide-process-stop "claude-code-ide-process" (instance &rest args))
(declare-function claude-code-ide-process-stop-later "claude-code-ide-process" (instance &rest args))
(declare-function claude-code-ide-control-hold "claude-code-ide-control" (instance-id))
(declare-function claude-code-ide-control-held-p "claude-code-ide-control" (instance-id))
(declare-function claude-code-ide-control-release "claude-code-ide-control" (instance-id))
(declare-function claude-code-ide-process-stop-many "claude-code-ide-process" (instances &rest args))
(defvar claude-code-ide-process-quit-timeout)

;;; Customization

(defgroup claude-code-ide nil
  "Claude Code integration for Emacs."
  :group 'tools
  :prefix "claude-code-ide-")

(defcustom claude-code-ide-cli-path "claude"
  "Path to the Claude Code CLI executable."
  :type 'string
  :group 'claude-code-ide)

(defcustom claude-code-ide-default-provider 'claude
  "Provider of a new instance when the start does not name one.
The value is the name of a registered provider; see
`claude-code-ide-provider-names'.  Each instance keeps its own
provider, so instances of several providers can run at once."
  :type 'symbol
  :group 'claude-code-ide)

(defcustom claude-code-ide-buffer-name-function #'claude-code-ide--default-buffer-name
  "Function to generate buffer names for Claude Code sessions.
The function is called with the working directory and should return a
string to use as the buffer name.  It may accept a second optional
argument, the instance name (nil for a project's first, unnamed
instance), to control how additional instances are named.
Single-argument functions keep working: the instance name is then
spliced into (or appended to) their result."
  :type 'function
  :group 'claude-code-ide)

(defcustom claude-code-ide-cli-debug nil
  "When non-nil, launch Claude Code with the -d debug flag."
  :type 'boolean
  :group 'claude-code-ide)

(defcustom claude-code-ide-cli-extra-flags ""
  "Additional flags to pass to the Claude Code CLI.
This should be a string of space-separated flags, e.g. \"--model opus\"."
  :type 'string
  :group 'claude-code-ide)

(defcustom claude-code-ide-cli-environment-unset nil
  "Environment variables to remove before the Claude Code CLI starts.
For example, (\"ANTHROPIC_API_KEY\") makes the CLI use the claude.ai
login instead of an API key that the Emacs environment holds.  Only
the CLI's environment changes; Emacs and its other processes keep
the variables."
  :type '(repeat string)
  :group 'claude-code-ide)

(defcustom claude-code-ide-system-prompt nil
  "System prompt to append to Claude's default system prompt.
When non-nil, the --append-system-prompt flag will be added with this value.
Set to nil to disable (default)."
  :type '(choice (const :tag "Disabled" nil)
                 (string :tag "System prompt text"))
  :group 'claude-code-ide)

(defcustom claude-code-ide-mcp-allowed-tools 'auto
  "Configuration for allowed MCP tools when MCP server is enabled.
Can be one of:
  \\='auto - Automatically allow all configured emacs-tools (default)
  nil - Disable the --allowedTools flag
  A string - Custom pattern/tools passed directly to --allowedTools
  A list of strings - List of specific tool names to allow"
  :type '(choice (const :tag "Auto (all emacs-tools)" auto)
                 (const :tag "Disabled" nil)
                 (string :tag "Custom pattern")
                 (repeat :tag "Specific tools" string))
  :group 'claude-code-ide)

(defcustom claude-code-ide-window-side 'right
  "Side of the frame where the Claude Code window should appear.
Can be `'left', `'right', `'top', or `'bottom'."
  :type '(choice (const :tag "Left" left)
                 (const :tag "Right" right)
                 (const :tag "Top" top)
                 (const :tag "Bottom" bottom))
  :group 'claude-code-ide)

(defcustom claude-code-ide-window-width 100
  "Body width of the Claude Code side window when opened on left or right.
This sets the usable text area width, excluding fringes and margins."
  :type 'integer
  :group 'claude-code-ide)

(defcustom claude-code-ide-window-height 20
  "Height of the Claude Code side window when opened on top or bottom."
  :type 'integer
  :group 'claude-code-ide)

(defcustom claude-code-ide-focus-on-open t
  "Whether to focus the Claude Code window when it opens."
  :type 'boolean
  :group 'claude-code-ide)

(defcustom claude-code-ide-focus-claude-after-ediff t
  "Whether to focus the Claude Code window after opening ediff.
When non-nil (default), focus returns to the Claude Code window
after opening ediff.  When nil, focus remains on the ediff control
window, allowing direct interaction with the diff controls."
  :type 'boolean
  :group 'claude-code-ide)

(defcustom claude-code-ide-show-claude-window-in-ediff t
  "Whether to show the Claude Code side window when viewing diffs.
When non-nil (default), the Claude Code side window is restored
after opening ediff.  When nil, the Claude Code window remains
hidden during diff viewing, giving you more screen space for the
diff comparison."
  :type 'boolean
  :group 'claude-code-ide)

(defcustom claude-code-ide-enable-execute-code t
  "Whether to expose the executeCode tool to the model.
When non-nil, Claude Code can evaluate Elisp expressions in Emacs
via the executeCode MCP tool.  Set to nil to hide the tool entirely."
  :type 'boolean
  :group 'claude-code-ide)

(defcustom claude-code-ide-use-ide-diff t
  "Whether to use IDE diff viewer for file differences.
When non-nil (default), Claude Code will open an IDE diff viewer
(ediff) when showing file changes.  When nil, Claude Code will
display diffs in the terminal instead."
  :type 'boolean
  :group 'claude-code-ide)

(defcustom claude-code-ide-switch-tab-on-ediff t
  "Whether to switch back to Claude's original tab when opening ediff.
When non-nil (default), Claude Code will switch back to the tab
where Claude Code was started when opening an ediff session.
When nil, the current tab remains active when ediff is opened."
  :type 'boolean
  :group 'claude-code-ide)

(defcustom claude-code-ide-ediff-frame nil
  "Whether to show diffs in a dedicated frame named \"ediff\".
When non-nil, ediff opens in that frame, which is created on demand and
deleted once no ediff is left in it; the Claude Code window stays in its
own frame.  When nil (default), ediff uses the selected frame."
  :type 'boolean
  :group 'claude-code-ide)

(defcustom claude-code-ide-use-side-window t
  "Whether to display Claude Code in a side window.
When non-nil (default), Claude Code opens in a dedicated side window
controlled by `claude-code-ide-window-side' and related settings.
When nil, Claude Code opens in a regular buffer that follows standard
display-buffer behavior."
  :type 'boolean
  :group 'claude-code-ide)

(defcustom claude-code-ide-side-window-scope 'all
  "Which sessions hold a side window at the same time.

`all'      Every session, from every project, owns a side window.
           Windows group by project.  This is the default.
`project'  Only one project's sessions stay on screen.  Displaying a
           session of another project removes the other project's
           windows first, and so does moving focus into a session
           buffer of another project.  All live sessions of the
           project you return to come back, each in its own window.
`single'   Every session shares one side window, so displaying a
           session replaces the one on screen.

A large number of sessions splits the side window area into small
windows under `all'.  Use `project' or `single' to bound it.

This setting has no effect when `claude-code-ide-use-side-window' is nil."
  :type '(choice (const :tag "All sessions, grouped by project" all)
                 (const :tag "One project at a time" project)
                 (const :tag "One window for everything" single))
  :group 'claude-code-ide)

(defcustom claude-code-ide-terminal-backend 'vterm
  "Terminal backend to use for Claude Code sessions.
Can be `vterm', `eat', or `ghostel'.  The vterm backend is the default
and provides a fully-featured terminal emulator.  The eat backend
is an alternative terminal emulator that may work better in some
environments.  The ghostel backend is the recommended one: it renders
Claude Code's TUI with the fewest artifacts (see the README)."
  :type '(choice (const :tag "vterm" vterm)
                 (const :tag "eat" eat)
                 (const :tag "ghostel" ghostel))
  :group 'claude-code-ide)

(defcustom claude-code-ide-keep-stopped-buffers t
  "When non-nil, the terminal buffer of an instance stays after its stop.
This holds for every stop: `claude-code-ide-stop', the stop operation
of a coordinator, the source of a handover, and a CLI that ends by
itself.  The CLI ends as before; a read-only copy of its buffer stays,
with the last screen and the suffix \" [stopped]\" in its name.  Close it
with \\[kill-buffer], or close all of a project with
`claude-code-ide-kill-stopped-buffers'.  A kill of the buffer of a
running instance still ends the instance and the buffer.
nil kills the buffer at the stop."
  :type 'boolean
  :group 'claude-code-ide)

(defcustom claude-code-ide-show-backend-recommendation t
  "When non-nil, recommend the ghostel backend once per Emacs session.
Starting an instance on the vterm or eat backend echoes a one-time
suggestion to try ghostel, which renders Claude Code's TUI with the
fewest artifacts.  Set to nil to silence the suggestion."
  :type 'boolean
  :group 'claude-code-ide)

(defcustom claude-code-ide-ghostel-evil-escape 'evil
  "How insert-state ESC is routed in the ghostel backend's Claude buffers.
Applied per buffer via `evil-ghostel--escape-mode', so it overrides the
global `evil-ghostel-escape' default for Claude Code sessions only.

Claude Code runs as a full-screen TUI (alt-screen / DECSET 1049), so
`evil-ghostel-escape's default `auto' routes ESC to the terminal and
never enters evil normal state.  The default here is `evil' so ESC
switches to normal state for editing the prompt; note that Claude then
no longer receives ESC as its interrupt key.

Valid values match `evil-ghostel-escape': `auto', `terminal', `evil'.
Set to nil to leave the buffer at the global `evil-ghostel-escape'
default.  Has no effect unless the `evil-ghostel' package is loaded and
the terminal backend is `ghostel'."
  :type '(choice (const :tag "Evil (ESC enters normal state)" evil)
                 (const :tag "Terminal (ESC sent to Claude)" terminal)
                 (const :tag "Auto (alt-screen heuristic)" auto)
                 (const :tag "Leave global default" nil))
  :group 'claude-code-ide)

(defcustom claude-code-ide-no-flicker nil
  "Enable Claude Code's flicker-free terminal renderer.
When non-nil, sets CLAUDE_CODE_NO_FLICKER=1 which activates an
alternative rendering mode that eliminates terminal flicker."
  :type 'boolean
  :group 'claude-code-ide)

(defcustom claude-code-ide-prevent-reflow-glitch t
  "Resize Claude Code terminals only when the window width changes.
When non-nil (default), a height-only window change keeps the
terminal's row count, so the terminal can be taller or shorter than its
window until the next width change.  Claude Code repaints its screen on
every resize, which makes the terminal scroll uncontrollably (vterm,
eat) or writes earlier output into the scrollback again (ghostel).
Applies to the vterm, eat and ghostel backends and takes effect when
the first Claude Code instance starts.
See: https://github.com/anthropics/claude-code/issues/1422"
  :type 'boolean
  :group 'claude-code-ide)

(defcustom claude-code-ide-vterm-anti-flicker t
  "Enable intelligent flicker reduction for vterm display.
When enabled, this feature optimizes terminal rendering by detecting
and batching rapid update sequences.  This provides smoother visual
output during complex terminal operations such as expanding text areas
and rapid screen updates.

This optimization applies only to vterm and uses advanced pattern
matching to maintain responsiveness while improving visual quality."
  :type 'boolean
  :group 'claude-code-ide)

(defcustom claude-code-ide-vterm-render-delay 0.005
  "Rendering optimization delay for batched terminal updates.
This parameter defines the collection window for related terminal
update sequences when anti-flicker mode is active.  The timing
balances visual smoothness with interaction responsiveness.

The 0.005 second (5ms) default delivers optimal rendering quality
with imperceptible latency."
  :type 'number
  :group 'claude-code-ide)

(define-obsolete-variable-alias
  'claude-code-ide-eat-initialization-delay
  'claude-code-ide-terminal-initialization-delay
  "0.2.6")

(defcustom claude-code-ide-terminal-initialization-delay 0.1
  "Initialization delay for terminal stability.
Provides a brief stabilization period when launching terminals
to ensure proper layout calculation and rendering.

The delay allows terminals to complete initial dimension calculations,
preventing display artifacts like prompt misalignment and cursor
positioning errors.  The 100ms default ensures reliable initialization
without noticeable latency."
  :type 'number
  :group 'claude-code-ide)

(defcustom claude-code-ide-eat-preserve-position t
  "Maintain terminal scroll position when switching windows.
When enabled, prevents the eat terminal from jumping to the top
when you switch focus to other windows and return.  This provides
a more stable viewing experience when working with multiple windows."
  :type 'boolean
  :group 'claude-code-ide)

;;; Constants

(defconst claude-code-ide--active-editor-notification-delay 0.1
  "Delay in seconds before sending active editor notification after connection.")

;;; Variables

(defvar claude-code-ide--cli-available nil
  "Whether Claude Code CLI is available and detected.")

(defvar claude-code-ide--session-counter 0
  "Monotonic counter making session IDs unique within this Emacs process.")

(defvar claude-code-ide--backend-recommendation-shown nil
  "Non-nil once the ghostel recommendation was echoed this Emacs session.")

(defvar claude-code-ide--last-accessed-buffer nil
  "The most recently accessed Claude Code buffer.")


;;; Vterm Rendering Optimization

(defvar-local claude-code-ide--vterm-render-queue nil
  "List of pending terminal output strings awaiting batched rendering.
Stored in reverse order for O(1) push, joined at flush time.")

(defvar-local claude-code-ide--vterm-render-timer nil
  "Timer for executing queued rendering operations.")

(defvar-local claude-code-ide--vterm-render-flush nil
  "Function that draws the queued output now, or nil when nothing waits.
The timer calls it, and so does the copy of a stopped terminal.")

(defun claude-code-ide--vterm-render-now (orig-fun process)
  "Draw the queued output of the current buffer now, with ORIG-FUN.
PROCESS is the process of the output.  After its exit,
`get-buffer-process' gives nil, but the filter still needs a process
with this buffer, so PROCESS stands in."
  (when claude-code-ide--vterm-render-timer
    (cancel-timer claude-code-ide--vterm-render-timer))
  (let ((queue claude-code-ide--vterm-render-queue))
    ;; Clear the queue first to prevent recursion
    (setq claude-code-ide--vterm-render-queue nil
          claude-code-ide--vterm-render-timer nil
          claude-code-ide--vterm-render-flush nil)
    (when queue
      (let ((inhibit-redisplay t)
            ;; Join list in correct order
            (data (apply #'concat (nreverse queue))))
        (funcall orig-fun (or (get-buffer-process (current-buffer)) process) data)))))

(defun claude-code-ide--count-escape-sequence (sequence input)
  "Count occurrences of escape SEQUENCE in INPUT.
More efficient than split-string + cl-count-if for simple counting."
  (let ((count 0) (start 0))
    (while (setq start (string-search sequence input start))
      (cl-incf count)
      (cl-incf start (length sequence)))
    count))

(defun claude-code-ide--vterm-smart-renderer (orig-fun process input)
  "Smart rendering filter for optimized vterm display updates.
This advanced filter analyzes terminal output patterns to identify
rapid update sequences that benefit from batched processing.
It significantly improves visual quality during complex operations.

ORIG-FUN is the underlying filter to enhance.
PROCESS is the terminal process being optimized.
INPUT contains the terminal output stream."
  (if (or (not claude-code-ide-vterm-anti-flicker)
          (not (claude-code-ide--session-buffer-p (process-buffer process))))
      ;; Feature disabled or not a Claude buffer, pass through normally
      (funcall orig-fun process input)
    (with-current-buffer (process-buffer process)
      ;; Fast path: plain text with no active queue skips all pattern detection
      ;; This optimizes the common case of typing in the prompt
      (if (and (not claude-code-ide--vterm-render-queue)
               (not (string-search "\033" input)))
          (funcall orig-fun process input)
        ;; Detect rapid terminal redraw sequences
        ;; Pattern analysis for complex terminal updates:
        ;; - Vertical cursor movements (ESC[<n>A)
        ;; - Line clearing operations (ESC[K)
        ;; - High escape sequence density
        (let* ((complex-redraw-detected
                ;; Pattern: vertical movement + clear, repeated
                (string-match-p "\033\\[[0-9]*A.*\033\\[K.*\033\\[[0-9]*A.*\033\\[K" input))
               (clear-count (claude-code-ide--count-escape-sequence "\033[K" input))
               (escape-count (cl-count ?\033 input))
               (input-length (length input))
               ;; High escape density indicates redrawing, not normal output
               (escape-density (if (> input-length 0)
                                   (/ (float escape-count) input-length)
                                 0)))
          ;; Optimize rendering for detected patterns:
          ;; 1. Complex redraw sequence detected, OR
          ;; 2. Escape sequence density exceeds threshold with line operations
          ;; 3. OR already queuing (to complete the sequence)
          (if (or complex-redraw-detected
                  (and (> escape-density 0.3)
                       (>= clear-count 2))
                  claude-code-ide--vterm-render-queue)
              (progn
                ;; Add to queue (list for O(1) push, joined at flush time)
                (push input claude-code-ide--vterm-render-queue)
                ;; Reset existing render timer
                (when claude-code-ide--vterm-render-timer
                  (cancel-timer claude-code-ide--vterm-render-timer))
                ;; Schedule optimized rendering
                ;; Timing calibrated for visual quality
                (setq claude-code-ide--vterm-render-flush
                      (lambda () (claude-code-ide--vterm-render-now orig-fun process)))
                (setq claude-code-ide--vterm-render-timer
                      (run-at-time claude-code-ide-vterm-render-delay nil
                                   (lambda (buf)
                                     (when (buffer-live-p buf)
                                       (with-current-buffer buf
                                         (when claude-code-ide--vterm-render-flush
                                           (funcall claude-code-ide--vterm-render-flush)))))
                                   (current-buffer))))
            ;; Standard processing for regular output
            (funcall orig-fun process input)))))))

(defvar-local claude-code-ide--saved-cursor-type nil
  "Saved cursor-type before entering vterm-copy-mode.")

(defun claude-code-ide--vterm-copy-mode-hook ()
  "Make sure cursor is visible in `vterm-copy-mode'.
Saves the current cursor-type when entering copy mode and restores it
when exiting, ensuring compatibility with evil-mode and other packages
that manage cursor appearance."
  (if vterm-copy-mode
      ;; Entering copy mode: save current cursor-type and make cursor visible
      (progn
        (setq claude-code-ide--saved-cursor-type cursor-type)
        (when (null cursor-type)
          (setq cursor-type t)))
    ;; Exiting copy mode: restore previous cursor-type
    (setq cursor-type claude-code-ide--saved-cursor-type)))

(defun claude-code-ide--configure-vterm-buffer ()
  "Configure vterm for enhanced performance and visual quality.
Establishes optimal terminal settings including rendering optimizations,
cursor management, and process buffering for superior user experience."
  ;; Disable automatic scrolling to bottom on output to prevent flickering
  (setq-local vterm-scroll-to-bottom-on-output nil)
  ;; Disable immediate redraw to batch updates and reduce flickering
  (when (boundp 'vterm--redraw-immididately)
    (setq-local vterm--redraw-immididately nil))
  ;; Try to prevent cursor flickering by disabling Emacs' own cursor management
  (setq-local cursor-in-non-selected-windows nil)
  (setq-local blink-cursor-mode nil)
  (setq-local cursor-type nil)  ; Let vterm handle the cursor entirely
  ;; disable hl-line-mode, eliminates another source of flicker
  (setq-local global-hl-line-mode nil)
  (when (featurep 'hl-line)
    (hl-line-mode -1))
  ;; make sure the non-breaking space in the prompt isn't themed
  (face-remap-add-relative 'nobreak-space :inherit 'default)
  ;; Register hook for copy-mode cursor visibility
  (add-hook 'vterm-copy-mode-hook #'claude-code-ide--vterm-copy-mode-hook nil t)
  ;; Increase process read buffering to batch more updates together
  (when-let* ((proc (get-buffer-process (current-buffer))))
    (set-process-query-on-exit-flag proc nil)
    ;; Try to make vterm read larger chunks at once
    (when (fboundp 'process-put)
      (process-put proc 'read-output-max 4096)))
  ;; Set up rendering optimization
  (when claude-code-ide-vterm-anti-flicker
    (advice-add 'vterm--filter :around #'claude-code-ide--vterm-smart-renderer)))


;;; Terminal Backend Abstraction

(defun claude-code-ide--terminal-ensure-backend ()
  "Ensure the selected terminal backend is available."
  (cond
   ((eq claude-code-ide-terminal-backend 'vterm)
    (unless (featurep 'vterm)
      (require 'vterm nil t))
    (unless (featurep 'vterm)
      (user-error "The package vterm is not installed.  Please install the vterm package or change `claude-code-ide-terminal-backend' to 'eat")))
   ((eq claude-code-ide-terminal-backend 'eat)
    (unless (featurep 'eat)
      (require 'eat nil t))
    (unless (featurep 'eat)
      (user-error "The package eat is not installed.  Please install the eat package or change `claude-code-ide-terminal-backend' to 'vterm")))
   ((eq claude-code-ide-terminal-backend 'ghostel)
    (unless (featurep 'ghostel)
      (require 'ghostel nil t))
    (unless (featurep 'ghostel)
      (user-error "The package ghostel is not installed.  Please install the ghostel package or change `claude-code-ide-terminal-backend' to `vterm' or `eat'"))
    (unless (fboundp 'ghostel-exec)
      (user-error "The installed ghostel package does not provide `ghostel-exec'.  Please update ghostel or change `claude-code-ide-terminal-backend' to `vterm' or `eat'")))
   (t
    (user-error "Invalid terminal backend: %s.  Valid options are 'vterm, 'eat, or 'ghostel" claude-code-ide-terminal-backend))))

(defun claude-code-ide--disable-ghostel-title-tracking ()
  "Disable Ghostel OSC title tracking in the current buffer."
  (cond
   ((boundp 'ghostel-set-title-function)
    (setq-local ghostel-set-title-function nil))
   ((boundp 'ghostel-enable-title-tracking)
    (setq-local ghostel-enable-title-tracking nil))))

(defun claude-code-ide--apply-ghostel-evil-escape ()
  "Set the buffer-local ESC routing for the current ghostel buffer.
Overrides `evil-ghostel--escape-mode' with
`claude-code-ide-ghostel-evil-escape' so ESC behaves as configured in
Claude Code sessions only, without touching the global
`evil-ghostel-escape' default.  A nil setting leaves the value that
`evil-ghostel-mode' derived from the global default in place.  No-op
unless `evil-ghostel-mode' is active in this buffer."
  (when (and claude-code-ide-ghostel-evil-escape
             (bound-and-true-p evil-ghostel-mode))
    (setq-local evil-ghostel--escape-mode claude-code-ide-ghostel-evil-escape)))

(defun claude-code-ide--terminal-send-string (string)
  "Send STRING to the terminal in the current buffer."
  (cond
   ((eq claude-code-ide-terminal-backend 'vterm)
    (vterm-send-string string))
   ((eq claude-code-ide-terminal-backend 'eat)
    (when eat-terminal
      (eat-term-send-string eat-terminal string)))
   ((eq claude-code-ide-terminal-backend 'ghostel)
    (if (fboundp 'ghostel-send-string)
        (ghostel-send-string string)
      (when-let* ((process (get-buffer-process (current-buffer))))
        (process-send-string process string))))
   (t
    (error "Unknown terminal backend: %s" claude-code-ide-terminal-backend))))

(defun claude-code-ide--terminal-send-escape ()
  "Send escape key to the terminal in the current buffer."
  (cond
   ((eq claude-code-ide-terminal-backend 'vterm)
    (vterm-send-escape))
   ((eq claude-code-ide-terminal-backend 'eat)
    (when eat-terminal
      (eat-term-send-string eat-terminal "\e")))
   ((eq claude-code-ide-terminal-backend 'ghostel)
    (claude-code-ide--terminal-send-string "\e"))
   (t
    (error "Unknown terminal backend: %s" claude-code-ide-terminal-backend))))

(defun claude-code-ide--terminal-send-return ()
  "Send return key to the terminal in the current buffer."
  (cond
   ((eq claude-code-ide-terminal-backend 'vterm)
    (vterm-send-return))
   ((eq claude-code-ide-terminal-backend 'eat)
    (when eat-terminal
      (eat-term-send-string eat-terminal "\r")))
   ((eq claude-code-ide-terminal-backend 'ghostel)
    (claude-code-ide--terminal-send-string "\r"))
   (t
    (error "Unknown terminal backend: %s" claude-code-ide-terminal-backend))))

(defun claude-code-ide--sync-terminal-dimensions (buffer window)
  "Sync terminal dimensions in BUFFER to match WINDOW size.
This ensures the terminal process has the correct dimensions after
the buffer has been displayed in its final window, which may differ
from the window where it was initially created."
  (when (and buffer window (buffer-live-p buffer) (window-live-p window))
    (with-current-buffer buffer
      (when-let* ((proc (get-buffer-process buffer)))
        (let ((height (window-body-height window))
              (width (window-body-width window)))
          (if (eq claude-code-ide-terminal-backend 'ghostel)
              (progn
                (when (fboundp 'ghostel--window-adjust-process-window-size)
                  (ghostel--window-adjust-process-window-size proc (list window)))
                (set-process-window-size proc height width))
            (set-process-window-size proc height width)))))))

(defun claude-code-ide--sync-all-session-windows ()
  "Send each visible Claude session's real window size to its terminal.

`claude-code-ide--terminal-reflow-filter' lets a resize reach the CLI only
when the window width changes, to work around Claude Code bug #1422. The
backend still resizes its own screen first, so after a height-only change
the terminal shows the new number of rows while the CLI keeps drawing for
the old one. Its input box then lands a line or more away from the cursor,
and typed text appears on the wrong line.

Stacking sessions in the side area makes exactly those changes: a new
window shortens its neighbours, and deleting one makes the others taller.
Call this after the package itself changes the layout. It gives each CLI
its real size once, and it leaves the filter in place for the transient
resizes that the filter exists to suppress."
  (dolist (window (window-list nil 'never))
    (let ((buffer (window-buffer window)))
      (when (claude-code-ide--session-buffer-p buffer)
        (claude-code-ide--sync-terminal-dimensions buffer window)))))

(defun claude-code-ide--setup-terminal-keybindings ()
  "Set up keybindings for the Claude Code terminal buffer.
This function binds:
- M-RET (Alt-Return) to insert a newline
- C-<escape> to send escape
- C-c C-x to drop the file or selection shown in the prompt"
  (cond
   ((eq claude-code-ide-terminal-backend 'vterm)
    ;; For vterm, we set up local keybindings in vterm-mode-map
    (local-set-key (kbd "S-<return>") #'claude-code-ide-insert-newline)
    (local-set-key (kbd "C-<escape>") #'claude-code-ide-send-escape)
    (local-set-key (kbd "C-c C-x") #'claude-code-ide-clear-selection))
   ((eq claude-code-ide-terminal-backend 'eat)
    ;; For eat, we need to modify the semi-char mode map which is the default
    ;; We use local-set-key to make it buffer-local
    (local-set-key (kbd "S-<return>") #'claude-code-ide-insert-newline)
    (local-set-key (kbd "C-<escape>") #'claude-code-ide-send-escape)
    (local-set-key (kbd "C-c C-x") #'claude-code-ide-clear-selection))
   ((eq claude-code-ide-terminal-backend 'ghostel)
    (local-set-key (kbd "S-<return>") #'claude-code-ide-insert-newline)
    (local-set-key (kbd "C-<escape>") #'claude-code-ide-send-escape)
    (local-set-key (kbd "C-c C-x") #'claude-code-ide-clear-selection))
   (t
    (error "Unknown terminal backend: %s" claude-code-ide-terminal-backend))))

;;; Terminal Reflow Glitch Prevention
;;
;; While `claude-code-ide-prevent-reflow-glitch' is non-nil, a Claude
;; Code terminal is resized only when its window's width changes;
;; height-only changes keep the terminal's row count (every resize
;; makes Claude Code repaint its screen, see
;; https://github.com/anthropics/claude-code/issues/1422).

(defconst claude-code-ide--reflow-advice
  '((vterm vterm--window-adjust-process-window-size
           . claude-code-ide--terminal-reflow-filter)
    (eat eat--adjust-process-window-size
         . claude-code-ide--terminal-reflow-filter)
    (ghostel ghostel--adjust-size
             . claude-code-ide--ghostel-reflow-filter))
  "Resize function and `:around' advice per terminal backend.
Each entry is (BACKEND FUNCTION . ADVICE).  ADVICE is installed on
FUNCTION when the first Claude Code instance starts and removed when
the last one exits.")

(defun claude-code-ide--terminal-scroll-mode-active-p ()
  "Determine if terminal is currently in scroll/copy mode."
  (pcase claude-code-ide-terminal-backend
    ('vterm (bound-and-true-p vterm-copy-mode))
    ('eat (not (bound-and-true-p eat--semi-char-mode)))
    (_ nil)))

(defun claude-code-ide--session-buffer-p (buffer)
  "Check if BUFFER belongs to a Claude Code session.
Recognition goes through the buffer's session backpointer rather than
its name, so custom naming schemes are recognized as well."
  (and (bufferp buffer)
       (buffer-live-p buffer)
       (buffer-local-value 'claude-code-ide--session buffer)))

(defun claude-code-ide--terminal-reflow-filter (original-fn &rest args)
  "Filter terminal reflows to prevent height-only resize triggers.
This wraps ORIGINAL-FN to suppress reflow signals unless the terminal
width has actually changed, working around the scrolling glitch."
  (let* ((base-result (apply original-fn args))
         (dimensions-stable t))
    ;; Examine each window showing a Claude session
    (dolist (win (window-list))
      (when-let* ((buf (window-buffer win))
                  ((claude-code-ide--session-buffer-p buf)))
        (let* ((new-width (window-width win))
               (cached-width (window-parameter win 'claude-code-ide-cached-width)))
          ;; Width change detected
          (unless (eql new-width cached-width)
            (setq dimensions-stable nil)
            (set-window-parameter win 'claude-code-ide-cached-width new-width)))))
    ;; Decide whether to allow reflow
    (cond
     ;; Not in a Claude buffer - pass through
     ((not (claude-code-ide--session-buffer-p (current-buffer)))
      base-result)
     ;; In scroll mode - suppress reflow
     ((claude-code-ide--terminal-scroll-mode-active-p)
      nil)
     ;; Dimensions changed - allow reflow
     ((not dimensions-stable)
      base-result)
     ;; No width change - suppress reflow
     (t nil))))

(defvar-local claude-code-ide--ghostel-sized nil
  "Non-nil once this buffer's ghostel terminal has taken a window size.
Until then `claude-code-ide--ghostel-reflow-filter' lets every resize
through, so the terminal leaves the size `ghostel-exec' gives a buffer
that is not displayed yet.")

(defun claude-code-ide--ghostel-keep-rows (size)
  "Return SIZE, a (COLUMNS . ROWS) pair, keeping the terminal's rows.
Once the current buffer's terminal has taken a window size, a SIZE
whose COLUMNS equal the terminal's width gets the terminal's current
row count as ROWS, so the terminal is not resized.  Any other SIZE is
returned unchanged."
  (if (and size
           claude-code-ide--ghostel-sized
           (eql (car size) ghostel--term-cols)
           (integerp ghostel--term-rows))
      (cons (car size) ghostel--term-rows)
    size))

(defun claude-code-ide--ghostel-reflow-filter (orig-fn window &rest args)
  "Call ORIG-FN with WINDOW and ARGS, skipping height-only resizes.
ORIG-FN is `ghostel--adjust-size', which sizes the terminal of
WINDOW's buffer from the default value of
`window-adjust-process-window-size-function'.  When WINDOW shows a
Claude Code buffer, that value is wrapped for the duration of the call
so the size computed for the buffer's own process passes through
`claude-code-ide--ghostel-keep-rows'; other buffers and processes get
the unwrapped result."
  (let ((buffer (and (window-live-p window) (window-buffer window))))
    (if (not (claude-code-ide--session-buffer-p buffer))
        (apply orig-fn window args)
      (let* ((adjust-fn (or (default-value 'window-adjust-process-window-size-function)
                            #'window-adjust-process-window-size-smallest))
             (computed nil)
             (result
              (cl-letf (((default-value 'window-adjust-process-window-size-function)
                         (lambda (process windows)
                           (let ((size (funcall adjust-fn process windows)))
                             (if (and (eq (current-buffer) buffer)
                                      (eq process ghostel--process))
                                 (progn
                                   (setq computed size)
                                   (claude-code-ide--ghostel-keep-rows size))
                               size)))))
                (apply orig-fn window args))))
        ;; The terminal counts as sized once it holds the size computed
        ;; from its window(s); a resize ghostel skipped leaves it unsized
        (when (and computed (buffer-live-p buffer))
          (with-current-buffer buffer
            (when (equal computed (cons ghostel--term-cols ghostel--term-rows))
              (setq claude-code-ide--ghostel-sized t))))
        result))))


;;; Helper Functions

(defvar claude-code-ide--naming-provider nil
  "Provider whose buffer name prefix `claude-code-ide--default-buffer-name' uses.
A start and a rename bind it to the provider of the instance.  nil
means the default provider.")

(defun claude-code-ide--buffer-name-prefix ()
  "Return the buffer name prefix of the provider of the buffer being named."
  (claude-code-ide-provider-buffer-name-prefix
   (or claude-code-ide--naming-provider
       (claude-code-ide-get-provider claude-code-ide-default-provider)
       (claude-code-ide-get-provider 'claude))))

(defun claude-code-ide--default-buffer-name (directory)
  "Generate default buffer name for DIRECTORY.
The name starts with the buffer name prefix of the instance's provider,
for example *claude-code[project]*."
  (format "*%s[%s]*"
          (claude-code-ide--buffer-name-prefix)
          (file-name-nondirectory (directory-file-name directory))))

;;; Session start specification and lifecycle hooks

(cl-defstruct (claude-code-ide-start-spec
               (:constructor claude-code-ide-start-spec-create)
               (:copier nil))
  "How one Claude Code instance is started.
A spec passed to `claude-code-ide--start-session' starts the instance
without prompts: in DIRECTORY, with INSTANCE-NAME (nil for the plain
unnamed slot)."
  (directory nil :type string :documentation "Project directory.")
  (instance-name nil :type (or null string)
                 :documentation "Instance name, or nil for the plain slot.")
  (continue nil :type boolean :documentation "Start with -c.")
  (resume nil :type boolean :documentation "Start with -r (interactive picker).")
  (resume-id nil :type (or null string)
             :documentation "CLI session id to resume with --resume.")
  (extra-flags nil :type (or null string)
               :documentation "Value of `claude-code-ide-cli-extra-flags' to use.
nil keeps the current value.")
  (prompt nil :type (or null string)
          :documentation "Initial prompt, sent as the first message.")
  (provider nil :type (or null symbol)
            :documentation "Provider name; nil means `claude-code-ide-default-provider'.")
  (instance-id nil :type (or null string)
               :documentation "Instance ID to start again, or nil for a new instance.")
  (last-generation nil :type (or null integer)
                   :documentation "Launch generation that a saved record of the
instance holds, or nil.  The new launch gets a higher one.")
  (role nil :type (or null string)
        :documentation "Optional role of the instance, for coordinators.")
  (fork nil :type boolean
        :documentation "Non-nil to start a new native conversation from the
history of RESUME-ID, with the provider's fork operation.  The native
ID of the instance is `unknown' until the CLI reports the new one.")
  (interactive nil :type boolean
               :documentation "Non-nil when the user asked for this start now.
The interactive start commands set it from `called-interactively-p'.
Only such a start may ask the user a question, for example whether to
trust the Codex status hooks.  A restore at Emacs start, a coordinator
launch or a timer leaves it nil."))

(defvar claude-code-ide-cli-args-functions nil
  "Functions that add arguments to the Claude CLI command line.
Only the launch of the `claude' provider calls them; an instance of
another provider gets none of these arguments.
Each function is called with SESSION and SPEC (a
`claude-code-ide-start-spec') before the CLI starts, and returns a
list of argument strings.  The arguments are shell-quoted and added
after `claude-code-ide-cli-extra-flags'.")

(defvar claude-code-ide-session-start-functions nil
  "Functions called after a Claude Code instance started.
Each function is called with SESSION and SPEC.  Errors are reported
and do not stop the start.")

(defvar claude-code-ide-session-prepare-functions nil
  "Functions called before the CLI process of an instance is spawned.
Each function is called with SESSION and LAUNCH, the start spec of
the launch, for every provider.  They run after the instance
descriptor and the MCP tools server session are registered, so that
the descriptor and its launch generation are known.  Errors are
reported and do not stop the start.
The session registry adds its provisional record here; this file
itself adds no function.")

(defvar claude-code-ide-session-start-failed-functions nil
  "Functions called when the start of an instance fails after its prepare hook.
Each function is called with SESSION, LAUNCH (the start spec of the
launch) and ERR, the error or quit of the start.  They run for every
start that ran `claude-code-ide-session-prepare-functions', also when
no terminal buffer exists, before the cleanup of the start.  Errors
are reported and do not stop the cleanup.
The session registry resolves its provisional record here.")

(defvar claude-code-ide-session-end-functions nil
  "Functions called when a Claude Code instance ends.
Each function is called with SESSION and REASON: `exited' when the
CLI process ended on its own, `killed' when Emacs ended a CLI that
still ran (its buffer was killed, or a stop command; also a CLI that
exits in the soft stop of `claude-code-ide--stop-session').  This also runs
for an instance whose start failed.  Errors are reported and do not
stop the cleanup.")

(defvar claude-code-ide-session-rename-functions nil
  "Functions called after a Claude Code instance was renamed.
Each function is called with SESSION.")

(defun claude-code-ide--run-session-hook (hook &rest args)
  "Call each function in HOOK with ARGS and report, not raise, errors."
  (run-hook-wrapped hook
                    (lambda (fn)
                      (condition-case err
                          (apply fn args)
                        (error
                         (message "Error in %s (%s): %s"
                                  hook fn (error-message-string err))))
                      nil)))

(defun claude-code-ide--collect-cli-args (session spec)
  "Return the arguments that `claude-code-ide-cli-args-functions' add.
SESSION and SPEC are passed to each function."
  (let ((args '()))
    (run-hook-wrapped 'claude-code-ide-cli-args-functions
                      (lambda (fn)
                        (setq args (append args (funcall fn session spec)))
                        nil))
    args))

(defun claude-code-ide--get-working-directory ()
  "Get the current working directory (project root or current directory)."
  (if-let* ((project (project-current)))
      (expand-file-name (project-root project))
    (expand-file-name default-directory)))

(defun claude-code-ide--get-buffer-name (&optional directory)
  "Get the base buffer name for a Claude Code session in DIRECTORY.
If DIRECTORY is not provided, use the current working directory."
  (funcall claude-code-ide-buffer-name-function
           (or directory (claude-code-ide--get-working-directory))))

(defun claude-code-ide--instance-buffer-name (directory instance-name)
  "Compute the terminal buffer name for INSTANCE-NAME in DIRECTORY.
`claude-code-ide-buffer-name-function' is called with both arguments
when it accepts two; the documented single-argument form keeps working
and gets INSTANCE-NAME spliced into (or appended to) its result.  A nil
INSTANCE-NAME always yields the plain single-instance name."
  (let* ((fn claude-code-ide-buffer-name-function)
         (max-arity (cdr (func-arity fn))))
    (if (or (eq max-arity 'many)
            (and (numberp max-arity) (>= max-arity 2)))
        (funcall fn directory instance-name)
      (let ((base (funcall fn directory)))
        (cond
         ((null instance-name) base)
         ((string-suffix-p "]*" base)
          (concat (substring base 0 -2) ":" instance-name "]*"))
         (t (format "%s<%s>" base instance-name)))))))

(defun claude-code-ide--generate-session-id (working-dir)
  "Generate a unique session ID for a new instance in WORKING-DIR."
  (format "claude-%s-%s-%d"
          (file-name-nondirectory (directory-file-name working-dir))
          (format-time-string "%Y%m%d-%H%M%S")
          (cl-incf claude-code-ide--session-counter)))

(defun claude-code-ide--buffer-session (&optional buffer)
  "Return the session owning BUFFER (default: the current buffer), or nil."
  (buffer-local-value 'claude-code-ide--session (or buffer (current-buffer))))

(defun claude-code-ide--session-display-name (session)
  "Return SESSION's user-facing name, e.g. \"proj\" or \"proj:refactor\"."
  (let ((project (file-name-nondirectory
                  (directory-file-name
                   (claude-code-ide-mcp-session-project-dir session))))
        (name (claude-code-ide-mcp-session-instance-name session)))
    (if name (format "%s:%s" project name) project)))

(defun claude-code-ide--touch-session (session)
  "Record SESSION as the most recently used instance."
  (setf (claude-code-ide-mcp-session-last-used session) (float-time))
  (when-let* ((buffer (claude-code-ide-mcp-session-buffer session)))
    (when (buffer-live-p buffer)
      (setq claude-code-ide--last-accessed-buffer buffer))))

(defun claude-code-ide--session-visible-p (session)
  "Return non-nil when SESSION's terminal has a window in the selected frame."
  (when-let* ((buffer (claude-code-ide-mcp-session-buffer session)))
    (and (buffer-live-p buffer)
         (get-buffer-window buffer))))

(defun claude-code-ide--visible-project-sessions (project-dir)
  "Return the PROJECT-DIR sessions visible in the selected frame."
  (cl-remove-if-not #'claude-code-ide--session-visible-p
                    (claude-code-ide-mcp--sessions-for-project project-dir)))

(defun claude-code-ide--read-project-session (prompt project-dir)
  "Pick one of PROJECT-DIR's sessions with PROMPT via `completing-read'."
  (let* ((sessions (claude-code-ide-mcp--sessions-for-project project-dir))
         (candidates (mapcar (lambda (session)
                               (cons (claude-code-ide--session-display-name session)
                                     session))
                             sessions)))
    (cond
     ((null sessions) nil)
     ((null (cdr sessions)) (car sessions))
     (t (cdr (assoc (completing-read prompt candidates nil t) candidates))))))

(defun claude-code-ide--resolve-session (intent &optional prompt)
  "Resolve which instance a command targets; nil when the project has none.
Resolution: a prefix argument always asks via PROMPT; a Claude terminal
buffer targets itself; a project with a single instance, or a single
visible one, is unambiguous.  Beyond that, INTENT `auto' picks the most
recently used instance (echoing the choice), while INTENT `prompt' asks
— guessing is acceptable for sends, not for destructive commands."
  (let* ((project-dir (claude-code-ide--get-working-directory))
         (sessions (claude-code-ide-mcp--sessions-for-project project-dir)))
    (cond
     ((and current-prefix-arg sessions)
      (claude-code-ide--read-project-session (or prompt "Claude instance: ")
                                             project-dir))
     (claude-code-ide--session claude-code-ide--session)
     ((null sessions) nil)
     ((null (cdr sessions)) (car sessions))
     (t
      (let ((visible (claude-code-ide--visible-project-sessions project-dir)))
        (cond
         ((and visible (null (cdr visible))) (car visible))
         ((eq intent 'prompt)
          (claude-code-ide--read-project-session (or prompt "Claude instance: ")
                                                 project-dir))
         (t
          (let ((session (claude-code-ide-mcp--mru-session project-dir)))
            (when session
              (message "Claude instance: %s"
                       (claude-code-ide--session-display-name session)))
            session))))))))

(defun claude-code-ide--auto-instance-name (project-dir &optional exclude-session)
  "Return the lowest free auto name in PROJECT-DIR: nil (plain) or \"2\", \"3\"...
EXCLUDE-SESSION's own name is treated as free (used while renaming)."
  (let ((taken (mapcar #'claude-code-ide-mcp-session-instance-name
                       (cl-remove exclude-session
                                  (claude-code-ide-mcp--sessions-for-project project-dir))))
        (n 1))
    (while (if (= n 1)
               (memq nil taken)
             (member (number-to-string n) taken))
      (cl-incf n))
    (if (= n 1) nil (number-to-string n))))

(defun claude-code-ide--free-instance-name (project-dir name)
  "Return NAME, or the lowest free auto name when it is in use.
NAME is in use when a live instance of PROJECT-DIR has it; nil stands
for the plain unnamed slot."
  (if (cl-some (lambda (session)
                 (equal name (claude-code-ide-mcp-session-instance-name session)))
               (claude-code-ide-mcp--sessions-for-project project-dir))
      (claude-code-ide--auto-instance-name project-dir)
    name))

(defun claude-code-ide--maybe-read-instance-name (project-dir)
  "Read an instance name for PROJECT-DIR, or return nil without a question.
Additional instances get an optional name; a prefix argument offers the
prompt for the first instance too."
  (when (or (claude-code-ide-mcp--sessions-for-project project-dir)
            current-prefix-arg)
    (claude-code-ide--read-instance-name project-dir)))

(defun claude-code-ide--read-instance-name (project-dir &optional prompt exclude-session)
  "Read and validate an instance name for PROJECT-DIR.
Empty input auto-numbers (nil = the plain unnamed slot).  PROMPT
overrides the default prompt; EXCLUDE-SESSION is ignored in collision
checks (used while renaming).  Returns the name string or nil."
  (let (name done)
    (while (not done)
      (setq name (string-trim
                  (read-string (or prompt "Instance name (empty for auto): "))))
      (cond
       ((string-empty-p name)
        (setq name (claude-code-ide--auto-instance-name project-dir exclude-session)
              done t))
       ((string-match-p "\\`[0-9]+\\'" name)
        (message "Numeric names are reserved for auto-numbering")
        (sit-for 1))
       ((string-match-p "[][*[:cntrl:]]" name)
        (message "Name cannot contain [, ], or *")
        (sit-for 1))
       ((cl-some (lambda (session)
                   (and (not (eq session exclude-session))
                        (equal name (claude-code-ide-mcp-session-instance-name session))))
                 (claude-code-ide-mcp--sessions-for-project project-dir))
        (message "Name already used in this project: %s" name)
        (sit-for 1))
       (t (setq done t))))
    name))

(defconst claude-code-ide--window-slot-block 16
  "Side-window slots reserved per project.
Slots order windows along a frame side; reserving a contiguous block
per project keeps one project's instances grouped together instead of
interleaved by global creation order.")

(defvar claude-code-ide--replace-copy-of nil
  "Instance ID whose visible copy the next new instance replaces, or nil.
The start of the target of a handover binds it to the source, so that
the target takes the side-window slot, and so the window, of the copy
of its source.  In a chain of handovers, the side area then does not
fill with copies.")

(defun claude-code-ide--assign-window-slot (project-dir)
  "Return a side-window slot for a new instance of PROJECT-DIR.
`claude-code-ide-side-window-scope' decides the rule:
`single' puts every instance in slot 0, `project' numbers each project
from 0, and `all' gives each project its own block of slots.  The slot
of the visible copy that the instance replaces comes first (see
`claude-code-ide--replace-copy-of')."
  (pcase claude-code-ide-side-window-scope
    ('single 0)
    (scope
     (or (claude-code-ide--replaced-copy-slot project-dir)
         (if (eq scope 'project)
             (claude-code-ide--slot-within-project project-dir)
           (claude-code-ide--slot-across-projects project-dir))))))

(defun claude-code-ide--replaced-copy-slot (project-dir)
  "Return the slot of the copy that a new instance of PROJECT-DIR replaces, or nil.
That is the copy that the instance `claude-code-ide--replace-copy-of'
left in PROJECT-DIR, when a window shows it and no running instance
has its slot."
  (when-let* ((id claude-code-ide--replace-copy-of)
              (keep (expand-file-name project-dir)))
    (cl-loop with used = (mapcar #'claude-code-ide-mcp-session-window-slot
                                 (claude-code-ide-mcp--active-sessions))
             for buffer in (buffer-list)
             for project = (buffer-local-value 'claude-code-ide--stopped-project buffer)
             for slot = (buffer-local-value 'claude-code-ide--stopped-slot buffer)
             when (and project slot
                       (equal (buffer-local-value 'claude-code-ide--stopped-instance-id buffer) id)
                       (string= (expand-file-name project) keep)
                       (not (memql slot used))
                       (get-buffer-window buffer t))
             return slot)))

(defun claude-code-ide--slot-within-project (project-dir)
  "Return the smallest slot that no live session of PROJECT-DIR uses.
The window of a copy of the project keeps its slot too.
Slots restart at 0 for each project, because `project' scope keeps only
one project on screen, so two projects never compete for a slot."
  (let ((used (append (cl-remove nil
                                 (mapcar #'claude-code-ide-mcp-session-window-slot
                                         (claude-code-ide-mcp--sessions-for-project project-dir)))
                      ;; The window of a copy keeps its slot
                      (claude-code-ide--stopped-slots project-dir)))
        (slot 0))
    (while (memq slot used)
      (cl-incf slot))
    slot))

(defun claude-code-ide--slot-across-projects (project-dir)
  "Return a side-window slot for a new instance of PROJECT-DIR.
Each project owns a block of `claude-code-ide--window-slot-block'
slots, so windows sort as emacs, emacs, src, src rather than by
creation order.  Within the block the smallest slot not used by any
live session, or by the window of a copy, is picked (the global check
also keeps legacy out-of-block slots collision-free)."
  (let* ((block claude-code-ide--window-slot-block)
         ;; The slots of the project: its sessions, and its visible copies
         (siblings (append (cl-remove nil
                                      (mapcar #'claude-code-ide-mcp-session-window-slot
                                              (claude-code-ide-mcp--sessions-for-project project-dir)))
                           (claude-code-ide--stopped-slots project-dir)))
         (all-slots (append (cl-remove nil
                                       (mapcar #'claude-code-ide-mcp-session-window-slot
                                               (claude-code-ide-mcp--active-sessions)))
                            (claude-code-ide--stopped-slots))))
    (cl-flet ((free-block-base ()
                (let ((used-bases (mapcar (lambda (slot) (floor slot block))
                                          all-slots))
                      (b 0))
                  (while (memq b used-bases)
                    (cl-incf b))
                  (* block b))))
      (let* ((base (if siblings
                       ;; Join the project's existing block
                       (* block (floor (car siblings) block))
                     ;; New project: smallest block no live session occupies
                     (free-block-base)))
             (slot base))
        (while (and (< slot (+ base block))
                    (memq slot all-slots))
          (cl-incf slot))
        ;; Block exhausted: overflow into a fresh block rather than
        ;; spilling into a neighboring project's block
        (when (>= slot (+ base block))
          (setq slot (free-block-base)))
        slot))))

(defun claude-code-ide--strip-new-tab-claude-windows (&rest _)
  "Remove cloned Claude side windows from a freshly created tab.
With `tab-bar-new-tab-choice' t a new tab clones the previous tab's
layout, duplicating instance windows across tabs; each duplicate then
toggles independently, which reads as broken toggling.  New tabs start
Claude-free instead — summon instances there explicitly."
  (dolist (window (window-list))
    (when (and (window-live-p window)
               (claude-code-ide--claude-buffer-project (window-buffer window)))
      (unless (ignore-errors (delete-window window) t)
        ;; The sole window of the tab cannot be deleted — show another
        ;; buffer in it instead
        (when (window-live-p window)
          (switch-to-prev-buffer window 'bury)
          (when (claude-code-ide--claude-buffer-project (window-buffer window))
            (set-window-buffer window (get-buffer-create "*scratch*"))))))))

(defun claude-code-ide--note-window-selection (frame)
  "Stamp MRU state when a Claude terminal window gets selected in FRAME.
Without this, typing into a visible instance would not make it the
most recently used one — only displaying or hiding windows would."
  (when-let* ((window (frame-selected-window frame))
              (session (claude-code-ide--buffer-session (window-buffer window))))
    (unless (claude-code-ide-mcp-session-cleanup-done session)
      (setf (claude-code-ide-mcp-session-last-used session) (float-time))
      (setq claude-code-ide--last-accessed-buffer (window-buffer window)))))

(defun claude-code-ide--maybe-recommend-ghostel ()
  "Suggest the ghostel backend once when running on vterm or eat."
  (when (and claude-code-ide-show-backend-recommendation
             (not claude-code-ide--backend-recommendation-shown)
             (memq claude-code-ide-terminal-backend '(vterm eat)))
    (setq claude-code-ide--backend-recommendation-shown t)
    (message "Claude Code IDE: ghostel is the recommended terminal backend (currently using %s) — see the README; set claude-code-ide-show-backend-recommendation to nil to hide this"
             claude-code-ide-terminal-backend)))

(defun claude-code-ide--maybe-install-global-advice ()
  "Install the global terminal advice when the first instance starts."
  (when (= (hash-table-count claude-code-ide-mcp--sessions) 1)
    (add-hook 'window-selection-change-functions
              #'claude-code-ide--note-window-selection)
    (when (boundp 'tab-bar-tab-post-open-functions)
      (add-hook 'tab-bar-tab-post-open-functions
                #'claude-code-ide--strip-new-tab-claude-windows))
    (when-let* ((advice (and claude-code-ide-prevent-reflow-glitch
                             (alist-get claude-code-ide-terminal-backend
                                        claude-code-ide--reflow-advice))))
      (advice-add (car advice) :around (cdr advice)))))

(defun claude-code-ide--cleanup-dead-sessions ()
  "Fully clean up sessions whose terminal process has died."
  (dolist (session (claude-code-ide-mcp--active-sessions))
    (let ((process (claude-code-ide-mcp-session-process session)))
      (when (and process (not (process-live-p process)))
        (claude-code-ide--cleanup-session session)))))

(defvar claude-code-ide--quit-stopped-processes nil
  "Non-nil while the quit cleans up the sessions whose CLIs it stopped.
`claude-code-ide--cleanup-session' then runs no stop of its own: the
stop of the quit has a time budget, and a second stop would wait
without one for a CLI that still runs.")

(defun claude-code-ide--cleanup-all-sessions ()
  "Clean up all active instances of every provider."
  ;; Emacs exits, so no buffer is worth a copy, also not in the
  ;; sentinels that run in the wait below
  (let ((claude-code-ide-keep-stopped-buffers nil))
    ;; End all CLIs first, with one short shared wait, so that each one
    ;; has time for its soft end before Emacs exits
    (when (fboundp 'claude-code-ide-process-stop-many)
      (condition-case err
          (claude-code-ide-process-stop-many (claude-code-ide-instances)
                                             ;; 1.5 s for all waits together
                                             :budget claude-code-ide-process-quit-timeout
                                             :timeout 1 :kill-wait 0.25 :scan nil)
        (error
         (message "Error stopping the agent CLIs: %s" (error-message-string err)))))
    (let ((claude-code-ide--quit-stopped-processes
           (fboundp 'claude-code-ide-process-stop-many)))
      (dolist (session (claude-code-ide-mcp--active-sessions))
        (claude-code-ide--cleanup-session session))))
  ;; A config file whose session is already gone from the table
  (claude-code-ide--delete-all-mcp-config-files))

(defconst claude-code-ide--quit-hook-depth -40
  "Depth of `claude-code-ide--cleanup-all-sessions' in `kill-emacs-hook'.
It runs after the session registry's hook (depth -50), which must mark
the exit first, and before ghostel's hook (depth 0), which sends
SIGKILL to its native children.")

(defun claude-code-ide--install-quit-hook ()
  "Put `claude-code-ide--cleanup-all-sessions' on `kill-emacs-hook'.
A second call, as at a reload, keeps the same depth."
  (remove-hook 'kill-emacs-hook #'claude-code-ide--cleanup-all-sessions)
  (add-hook 'kill-emacs-hook #'claude-code-ide--cleanup-all-sessions
            claude-code-ide--quit-hook-depth))

;; Ensure cleanup on Emacs exit
(claude-code-ide--install-quit-hook)

(defun claude-code-ide--hide-foreign-side-windows (project-dir)
  "Delete every Claude side window whose project is not PROJECT-DIR.
This is how `project' scope keeps one project on screen.  Only windows
that hold a Claude session buffer, or the buffer that a stopped
instance left, are touched."
  (when project-dir
    (let ((keep (expand-file-name project-dir)))
      (dolist (win (window-list nil 'never))
        (when (and (window-live-p win)
                   (window-parameter win 'window-side))
          (when-let* ((dir (claude-code-ide--claude-buffer-project (window-buffer win))))
            (unless (string= (expand-file-name dir) keep)
              (delete-window win))))))))

(defun claude-code-ide--show-project-side-windows (project-dir focus-buffer)
  "Display every live session of PROJECT-DIR, then select FOCUS-BUFFER.

In `project' scope a swap removes the other projects' windows. Without this
step, returning to a project with several sessions showed only the one you
selected, and its siblings stayed hidden. Each sibling keeps its own slot,
so the side area splits the way it did before you left the project.

Displaying a buffer marks its session as used. Restore the previous times,
so the siblings do not move ahead of the session you chose in the order
that `claude-code-ide-switch-to-buffer' uses."
  (let* ((sessions (claude-code-ide-mcp--sessions-for-project project-dir))
         (saved (mapcar (lambda (session)
                          (cons session
                                (claude-code-ide-mcp-session-last-used session)))
                        sessions))
         (claude-code-ide-focus-on-open nil))
    (dolist (session sessions)
      (let ((buffer (claude-code-ide-mcp-session-buffer session)))
        (when (and (buffer-live-p buffer)
                   (not (get-buffer-window buffer)))
          (claude-code-ide--display-buffer-in-side-window buffer))))
    (dolist (pair saved)
      (setf (claude-code-ide-mcp-session-last-used (car pair)) (cdr pair)))
    (setq claude-code-ide--last-accessed-buffer focus-buffer)
    ;; Deleting other projects' windows made these taller without any display
    ;; call, so resync here as well.
    (claude-code-ide--sync-all-session-windows)
    (when-let* ((window (get-buffer-window focus-buffer)))
      (select-window window))))

(defvar claude-code-ide--swapping-side-windows nil
  "Non-nil while a side-window swap runs, to stop the hook re-entering.")

(defun claude-code-ide--maybe-swap-side-windows (&optional _frame)
  "Put the selected Claude session in the side area, alone for its project.

Runs from `window-selection-change-functions' in `project' scope. It does
two things when a Claude session buffer becomes selected:

  1. Removes the side windows of every other project.
  2. Moves the buffer into the side area when it is not already there.
  3. Brings back the project's other live sessions, each in its own slot.

Step 2 is what makes ordinary commands work. C-x b calls
`switch-to-buffer', which does not consult `display-buffer-alist' unless
`switch-to-buffer-obey-display-actions' is set, and it cannot reuse a side
window because the package dedicates those. So the buffer lands in a split
window instead. This moves it where it belongs and disposes of the split.

Selecting an ordinary buffer does nothing, so reading a file of another
project leaves the windows alone.

The work runs from a timer rather than inside the hook, because changing
windows while the hook runs would call the hook again."
  (when (and claude-code-ide-use-side-window
             (eq claude-code-ide-side-window-scope 'project)
             (not claude-code-ide--swapping-side-windows))
    (let* ((buffer (window-buffer (selected-window)))
           (frame (window-frame (selected-window)))
           (session (claude-code-ide--buffer-session buffer)))
      (when session
        (setq claude-code-ide--swapping-side-windows t)
        (run-at-time
         0 nil
         (lambda ()
           (unwind-protect
               ;; Focus may have moved to another frame before the timer runs.
               (with-selected-frame (if (frame-live-p frame) frame (selected-frame))
                 (claude-code-ide--hide-foreign-side-windows
                  (claude-code-ide-mcp-session-project-dir session))
                 (let ((window (get-buffer-window buffer)))
                   (when (and (window-live-p window)
                              (not (window-parameter window 'window-side)))
                     ;; Dispose of the window the switch created. Fall back
                     ;; to the previous buffer when it cannot be deleted,
                     ;; for example when it is the only window.
                     (condition-case nil
                         (delete-window window)
                       (error (switch-to-prev-buffer window)))
                     (when-let* ((side (claude-code-ide--display-buffer-in-side-window
                                        buffer)))
                       (select-window side))))
                 ;; Bring back the project's other sessions as well.
                 (claude-code-ide--show-project-side-windows
                  (claude-code-ide-mcp-session-project-dir session) buffer))
             (setq claude-code-ide--swapping-side-windows nil))))))))

;; The function returns at once unless the scope is `project', so adding the
;; hook is harmless in the other scopes.
(add-hook 'window-selection-change-functions
          #'claude-code-ide--maybe-swap-side-windows)


(defun claude-code-ide--display-buffer-in-side-window (buffer)
  "Display BUFFER in a side window according to customization.
The window is displayed on the side specified by
`claude-code-ide-window-side' with dimensions from
`claude-code-ide-window-width' or `claude-code-ide-window-height'.
If `claude-code-ide-focus-on-open' is non-nil, the window is selected.
A dedicated diff frame never gets the window: then it goes to another
frame (see `claude-code-ide-mcp-call-outside-ediff-frame')."
  (if (fboundp 'claude-code-ide-mcp-call-outside-ediff-frame)
      (claude-code-ide-mcp-call-outside-ediff-frame
       (lambda () (claude-code-ide--display-buffer-in-side-window-here buffer)))
    (claude-code-ide--display-buffer-in-side-window-here buffer)))

(defun claude-code-ide--display-buffer-in-side-window-here (buffer)
  "Display BUFFER in a side window of the selected frame.
See `claude-code-ide--display-buffer-in-side-window'."
  ;; In `project' scope only one project stays on screen.  Remove the other
  ;; projects' windows before this one is displayed.
  (when (and claude-code-ide-use-side-window
             (eq claude-code-ide-side-window-scope 'project))
    (claude-code-ide--hide-foreign-side-windows
     (when-let* ((session (claude-code-ide--buffer-session buffer)))
       (claude-code-ide-mcp-session-project-dir session))))
  (let ((window
         (if claude-code-ide-use-side-window
             ;; Use side window
             (let* ((side claude-code-ide-window-side)
                    ;; Each instance owns a slot, so several instances can
                    ;; be visible side by side instead of evicting each other
                    (slot (or (when-let* ((session (claude-code-ide--buffer-session buffer)))
                                (claude-code-ide-mcp-session-window-slot session))
                              (buffer-local-value 'claude-code-ide--stopped-slot buffer)
                              0))
                    (window-parameters '((no-delete-other-windows . t)))
                    (display-buffer-alist
                     `((,(regexp-quote (buffer-name buffer))
                        (display-buffer-in-side-window)
                        (side . ,side)
                        (slot . ,slot)
                        ,@(when (memq side '(left right))
                            `((window-width
                               . ,(lambda (win)
                                    (let ((delta (- claude-code-ide-window-width
                                                    (window-body-width win))))
                                      (unless (zerop delta)
                                        (window-resize win delta t)))))))
                        ,@(when (memq side '(top bottom))
                            `((window-height . ,claude-code-ide-window-height)))
                        (window-parameters . ,window-parameters)))))
               (display-buffer buffer))
           ;; Use regular buffer
           (display-buffer buffer))))
    ;; Update last accessed buffer whenever we display a Claude buffer
    (setq claude-code-ide--last-accessed-buffer buffer)
    (when-let* ((session (claude-code-ide--buffer-session buffer)))
      (setf (claude-code-ide-mcp-session-last-used session) (float-time)))
    ;; Select the window to give it focus if configured to do so
    (when (and window claude-code-ide-focus-on-open)
      (select-window window))
    ;; For bottom/top windows, explicitly set the height
    (when (and window
               claude-code-ide-use-side-window
               (memq claude-code-ide-window-side '(top bottom)))
      (set-window-text-height window claude-code-ide-window-height))
    ;; Dedicate every Claude side window so unrelated display-buffer calls
    ;; don't reuse a visible instance's window
    (when (and window claude-code-ide-use-side-window)
      (set-window-dedicated-p window t))
    ;; Keep the side window's width (left/right) or height (top/bottom)
    ;; through frame resizes and `balance-windows', so the terminal is not
    ;; resized and reflowed by unrelated window changes.  Dragging the
    ;; window's divider still resizes it and lifts this until the buffer
    ;; is displayed again.
    (when (and window claude-code-ide-use-side-window)
      (window-preserve-size window
                            (and (memq claude-code-ide-window-side '(left right)) t)
                            t))
    ;; Sync terminal dimensions with the actual window size
    ;; This is necessary because vterm/eat may have been created with
    ;; different dimensions before being displayed in this window
    (when window
      (claude-code-ide--sync-terminal-dimensions buffer window)
      ;; Showing this window changed its neighbours' heights too, and the
      ;; reflow filter keeps height-only changes from reaching their CLIs.
      (claude-code-ide--sync-all-session-windows))
    window))

(defvar-local claude-code-ide--stopped-project nil
  "The project folder of the instance whose stop left this buffer.")
(put 'claude-code-ide--stopped-project 'permanent-local t)

(defvar-local claude-code-ide--stopped-slot nil
  "The side-window slot of the instance whose stop left this buffer.")
(put 'claude-code-ide--stopped-slot 'permanent-local t)

(defvar-local claude-code-ide--stopped-instance-id nil
  "The instance ID of the instance whose stop left this buffer.")
(put 'claude-code-ide--stopped-instance-id 'permanent-local t)

(defun claude-code-ide--stopped-slots (&optional project-dir)
  "Return the slots of the stopped buffers that a window shows.
With PROJECT-DIR, only those of the buffers that its instances left.
A new instance does not take such a slot, so it does not take the
window of the copy."
  (let ((keep (and project-dir (expand-file-name project-dir)))
        (slots nil))
    (dolist (buffer (buffer-list))
      (let ((project (buffer-local-value 'claude-code-ide--stopped-project buffer))
            (slot (buffer-local-value 'claude-code-ide--stopped-slot buffer)))
        (when (and project slot
                   (or (not keep) (string= (expand-file-name project) keep))
                   (get-buffer-window buffer t))
          (push slot slots))))
    slots))

(define-derived-mode claude-code-ide-stopped-mode special-mode "Stopped"
  "Mode of the buffer that a stopped instance left.
The buffer holds the text of the terminal at the stop, with its faces,
read-only.  It has no terminal keys, so no key goes to another
instance.  See `claude-code-ide-keep-stopped-buffers'."
  (setq-local revert-buffer-function
              (lambda (&rest _)
                (message "This buffer holds the last screen of a stopped instance"))))

(defun claude-code-ide--claude-buffer-project (buffer)
  "Return the project folder of BUFFER, a terminal of an instance, or nil.
This is also true of a buffer that a stopped instance left."
  (when (buffer-live-p buffer)
    (if-let* ((session (claude-code-ide--buffer-session buffer)))
        (claude-code-ide-mcp-session-project-dir session)
      (buffer-local-value 'claude-code-ide--stopped-project buffer))))

(defun claude-code-ide--relayout-side-windows (sessions)
  "Rebuild this frame's visible side panel for SESSIONS and the current scope.
Keep the selected session, ordinary windows, session usage times, and
the start and point of each window.  A frame without a visible panel
stays that way."
  (let* ((windows (cl-remove-if-not
                   (lambda (window)
                     (and (window-parameter window 'window-side)
                          (claude-code-ide--claude-buffer-project
                           (window-buffer window))))
                   (window-list nil 'never)))
         (buffers (mapcar #'window-buffer windows))
         (views (mapcar (lambda (window)
                          (list (window-buffer window) (window-start window)
                                (window-point window)))
                        windows))
         (selected (selected-window))
         (focus (or (and (memq (window-buffer selected) buffers)
                         (window-buffer selected))
                    (and (memq claude-code-ide--last-accessed-buffer buffers)
                         claude-code-ide--last-accessed-buffer)
                    (car buffers))))
    (when focus
      (let* ((project (claude-code-ide--claude-buffer-project focus))
             (targets
              (if (eq claude-code-ide-side-window-scope 'single)
                  (list focus)
                (append
                 (mapcar #'claude-code-ide-mcp-session-buffer
                         (if (eq claude-code-ide-side-window-scope 'project)
                             (claude-code-ide-mcp--sessions-for-project project)
                           sessions))
                 (cl-remove-if-not
                  (lambda (buffer)
                    (and (buffer-local-value 'claude-code-ide--stopped-project buffer)
                         (or (eq claude-code-ide-side-window-scope 'all)
                             (equal (claude-code-ide--claude-buffer-project buffer)
                                    project))))
                  buffers))))
             (claude-code-ide-focus-on-open nil))
        (dolist (window windows)
          (delete-window window))
        ;; Display the chosen session last so it also wins a shared slot.
        (dolist (buffer (append (delq focus (delete-dups targets)) (list focus)))
          (when (buffer-live-p buffer)
            (let* ((session (claude-code-ide--buffer-session buffer))
                   (used (and session (claude-code-ide-mcp-session-last-used session))))
              (unwind-protect
                  (claude-code-ide--display-buffer-in-side-window buffer)
                (when session
                  (setf (claude-code-ide-mcp-session-last-used session) used))))))
        (pcase-dolist (`(,buffer . ,view) views)
          (when-let* ((window (cl-find-if (lambda (window)
                                            (window-parameter window 'window-side))
                                          (get-buffer-window-list buffer))))
            (apply #'claude-code-ide--set-window-view window view)))
        (setq claude-code-ide--last-accessed-buffer focus)
        (when (memq selected windows)
          (when-let* ((window (get-buffer-window focus)))
            (select-window window)))))))

(defun claude-code-ide--reassign-stopped-slots (buffers)
  "Give each stopped buffer of BUFFERS a new slot for the current scope.
The old slots are cleared first, so that the allocator can reuse them."
  (dolist (buffer buffers)
    (with-current-buffer buffer
      (setq claude-code-ide--stopped-slot nil)))
  (dolist (buffer buffers)
    (with-current-buffer buffer
      (setq claude-code-ide--stopped-slot
            (claude-code-ide--assign-window-slot claude-code-ide--stopped-project)))))

(defun claude-code-ide--stopped-slot-taken-p (buffer)
  "Return non-nil when the slot of the stopped BUFFER needs a change.
That is when it has no slot, or shares its slot with a running instance
or another visible stopped buffer (in `project' scope, only with those
of its own project).  In `single' scope each slot but 0 needs a change.
In `all' scope, a slot in the block of another project's instance needs
a change too, because the allocator groups a project by the block of
its slots."
  (let* ((slot (buffer-local-value 'claude-code-ide--stopped-slot buffer))
         (project (buffer-local-value 'claude-code-ide--stopped-project buffer))
         (own (and (eq claude-code-ide-side-window-scope 'project) project)))
    (or (null slot)
        (and (eq claude-code-ide-side-window-scope 'single) (/= slot 0))
        (memql slot (mapcar #'claude-code-ide-mcp-session-window-slot
                            (if own
                                (claude-code-ide-mcp--sessions-for-project own)
                              (claude-code-ide-mcp--active-sessions))))
        ;; The list holds the slot of BUFFER itself once
        (> (cl-count slot (claude-code-ide--stopped-slots own)) 1)
        (and (eq claude-code-ide-side-window-scope 'all)
             (let ((block claude-code-ide--window-slot-block)
                   ;; The slots of the instances and visible copies of other projects
                   (others (append
                            (mapcar #'claude-code-ide-mcp-session-window-slot
                                    (cl-set-difference
                                     (claude-code-ide-mcp--active-sessions)
                                     (claude-code-ide-mcp--sessions-for-project project)))
                            (cl-set-difference (claude-code-ide--stopped-slots)
                                               (claude-code-ide--stopped-slots project)))))
               (cl-some (lambda (other)
                          (and other (= (floor other block) (floor slot block))))
                        others))))))

(defun claude-code-ide--call-with-layout-rollback (sessions stopped function)
  "Call FUNCTION, which changes the session layout, and return its value.
Keep `claude-code-ide--last-accessed-buffer'.  After an error or a
quit, put back the scope, the slots of SESSIONS and of the stopped
buffers STOPPED, and the windows of each frame, and give each CLI the
size of its restored window."
  (let ((claude-code-ide--swapping-side-windows t)
        (last-buffer claude-code-ide--last-accessed-buffer)
        (scope claude-code-ide-side-window-scope)
        (slots (mapcar #'claude-code-ide-mcp-session-window-slot sessions))
        (stopped-slots (mapcar (lambda (buffer)
                                 (buffer-local-value 'claude-code-ide--stopped-slot buffer))
                               stopped))
        (configurations (mapcar #'current-window-configuration (frame-list)))
        (done nil))
    (unwind-protect
        (prog1 (funcall function)
          (setq done t))
      (setq claude-code-ide--last-accessed-buffer last-buffer)
      (unless done
        (setq claude-code-ide-side-window-scope scope)
        (cl-mapc (lambda (session slot)
                   (setf (claude-code-ide-mcp-session-window-slot session) slot))
                 sessions slots)
        (cl-mapc (lambda (buffer slot)
                   (with-current-buffer buffer
                     (setq claude-code-ide--stopped-slot slot)))
                 stopped stopped-slots)
        (mapc #'set-window-configuration configurations)
        ;; The displays before the failure resized their CLIs
        (dolist (frame (frame-list))
          (with-selected-frame frame
            (with-demoted-errors "Session layout rollback: %S"
              (claude-code-ide--sync-all-session-windows))))))))

(defun claude-code-ide--apply-pending-side-window-layout (&rest _)
  "Rebuild a saved tab's side panel after its layout scope changed."
  (let ((tab (assq 'current-tab (frame-parameter nil 'tabs))))
    (when (and claude-code-ide-use-side-window
               (alist-get 'claude-code-ide-layout-pending (cdr tab)))
      (let* ((sessions (claude-code-ide-mcp--active-sessions))
             (frame (selected-frame))
             ;; A copy keeps a free slot: another frame can show the copy
             ;; in it.  A copy that only a hidden tab showed during a
             ;; scope change kept its old slot, which can be taken now.
             (taken (cl-remove-if-not
                     #'claude-code-ide--stopped-slot-taken-p
                     (delete-dups (mapcar #'window-buffer
                                          (claude-code-ide--stopped-windows)))))
             (old-slots (mapcar (lambda (buffer)
                                  (buffer-local-value 'claude-code-ide--stopped-slot buffer))
                                taken)))
        (claude-code-ide--call-with-layout-rollback
         sessions taken
         (lambda ()
           (claude-code-ide--reassign-stopped-slots taken)
           (claude-code-ide--relayout-side-windows sessions)
           ;; All frames share the slot of a copy: rebuild each other
           ;; frame that shows a copy whose slot changed
           (let ((moved (cl-loop for buffer in taken
                                 for old in old-slots
                                 unless (eql old (buffer-local-value
                                                  'claude-code-ide--stopped-slot buffer))
                                 collect buffer)))
             (dolist (other (frame-list))
               (when (and (not (eq other frame))
                          (cl-some (lambda (buffer) (get-buffer-window buffer other))
                                   moved))
                 (with-selected-frame other
                   (claude-code-ide--relayout-side-windows sessions)))))
           (setf (alist-get 'claude-code-ide-layout-pending (cdr tab)) nil)))))))

;; `tab-bar-tab-post-select-functions' is only available from Emacs 30.
(advice-add 'tab-bar-select-tab :after #'claude-code-ide--apply-pending-side-window-layout)

(defun claude-code-ide-unload-function ()
  "Remove the tab advice and the window hook that the package adds at load.
`unload-feature' cleans neither of them: the hook variable does not end
in -hook.  Return nil, so that the normal unload goes on."
  (advice-remove 'tab-bar-select-tab #'claude-code-ide--apply-pending-side-window-layout)
  (remove-hook 'window-selection-change-functions #'claude-code-ide--maybe-swap-side-windows)
  nil)

;;;###autoload
(defun claude-code-ide-set-side-window-scope (scope)
  "Set the session window layout to SCOPE and rearrange visible panels.
SCOPE is `all', `project', or `single'; see
`claude-code-ide-side-window-scope'.  Running sessions keep their buffers
and processes.  Hidden panels stay hidden.  The choice lasts for this
Emacs session; use Customize to save it for future starts.  Saved tabs
adopt the layout when selected."
  (interactive
   (list (intern (completing-read "Session layout: " '("all" "project" "single")
                                  nil t nil nil
                                  (symbol-name claude-code-ide-side-window-scope)))))
  (unless (memq scope '(all project single))
    (user-error "Unknown session window scope: %S" scope))
  (let* ((sessions (sort (claude-code-ide-mcp--active-sessions)
                         (lambda (a b)
                           (< (or (claude-code-ide-mcp-session-window-slot a) 0)
                              (or (claude-code-ide-mcp-session-window-slot b) 0)))))
         (stopped (cl-remove-if-not
                   (lambda (buffer)
                     (and (buffer-local-value 'claude-code-ide--stopped-project buffer)
                          (get-buffer-window buffer t)))
                   (buffer-list))))
    (claude-code-ide--call-with-layout-rollback
     sessions stopped
     (lambda ()
       (setq claude-code-ide-side-window-scope scope)
       ;; Clear old allocations before using the allocator for the new scope.
       (dolist (session sessions)
         (setf (claude-code-ide-mcp-session-window-slot session) nil))
       (dolist (buffer stopped)
         (with-current-buffer buffer
           (setq claude-code-ide--stopped-slot nil)))
       (dolist (session sessions)
         (setf (claude-code-ide-mcp-session-window-slot session)
               (claude-code-ide--assign-window-slot
                (claude-code-ide-mcp-session-project-dir session))))
       (claude-code-ide--reassign-stopped-slots stopped)
       (when claude-code-ide-use-side-window
         (dolist (frame (frame-list))
           (with-selected-frame frame
             (claude-code-ide--relayout-side-windows sessions)))
         ;; Mark the saved tabs only after every frame is rebuilt
         (dolist (frame (frame-list))
           (dolist (tab (frame-parameter frame 'tabs))
             (unless (eq (car tab) 'current-tab)
               (setf (alist-get 'claude-code-ide-layout-pending (cdr tab)) t))))))))
  (message "Session layout: %s" scope))

(defun claude-code-ide--stopped-buffers-p ()
  "Return non-nil when a buffer that a stopped instance left lives."
  (cl-some (lambda (buffer)
             (buffer-local-value 'claude-code-ide--stopped-project buffer))
           (buffer-list)))

(defun claude-code-ide--stopped-buffer-of (session)
  "Return the live buffer that the stop of SESSION left, or nil.
A session that began before a reload added the slot has the old
layout of the struct; it has no copy."
  (let ((buffer (ignore-errors (claude-code-ide-mcp-session-stopped-buffer session))))
    (and (buffer-live-p buffer) buffer)))

(defun claude-code-ide--stopped-windows (&optional project-dir)
  "Return the windows of the selected frame that show a stopped buffer.
With PROJECT-DIR, only those of the buffers that its instances left."
  (let ((keep (and project-dir (expand-file-name project-dir))))
    (cl-remove-if-not
     (lambda (window)
       (let ((project (buffer-local-value 'claude-code-ide--stopped-project
                                          (window-buffer window))))
         (and project (or (not keep) (string= (expand-file-name project) keep)))))
     (window-list nil 'never))))

(defun claude-code-ide--flush-terminal-output (buffer)
  "Draw the output that the terminal BUFFER has not drawn yet.
vterm, eat and ghostel draw from timers, and the vterm render queue of
this package waits too; without this, a copy misses the last output.
Each step uses private parts of its backend."
  (with-current-buffer buffer
    (dolist (step
             (list
              (cons "the render queue"
                    (lambda ()
                      (when claude-code-ide--vterm-render-flush
                        (funcall claude-code-ide--vterm-render-flush))))
              (cons "vterm"
                    (lambda ()
                      (when-let* ((timer (bound-and-true-p vterm--redraw-timer)))
                        (cancel-timer timer)
                        (vterm--delayed-redraw buffer))))
              (cons "eat"
                    (lambda ()
                      (when (and (bound-and-true-p eat--pending-output-chunks)
                                 (fboundp 'eat--process-output-queue))
                        (eat--process-output-queue buffer))))
              (cons "ghostel"
                    (lambda ()
                      (when-let* ((timer (bound-and-true-p ghostel--redraw-timer)))
                        (cancel-timer timer)
                        (setq ghostel--redraw-timer nil)
                        (ghostel--redraw-now buffer))))))
      ;; These are private parts of the backends: a failure must not stop
      ;; the copy, but the debug log tells which part broke
      (condition-case err
          (funcall (cdr step))
        (error
         (claude-code-ide-debug "Flush of %s before the copy failed: %s"
                                (car step) (error-message-string err)))))))

(defun claude-code-ide--output-not-drawn-p (buffer)
  "Return non-nil when the terminal BUFFER can have output that it did not draw.
ghostel draws only in a window: the output of a hidden terminal waits
until a window shows it, also after the flush.  `ghostel--pending-redraw'
tells; without it, a ghostel terminal that no window shows counts."
  (with-current-buffer buffer
    (and (derived-mode-p 'ghostel-mode)
         (if (boundp 'ghostel--pending-redraw)
             (symbol-value 'ghostel--pending-redraw)
           (not (get-buffer-window buffer t))))))

(defun claude-code-ide--set-window-view (window start point)
  "Give WINDOW the START and the POINT, both within the size of its buffer."
  (let ((size (with-current-buffer (window-buffer window) (point-max))))
    (set-window-start window (min start size) t)
    (set-window-point window (min point size))))

(defun claude-code-ide--move-windows (from to)
  "Show the buffer TO in each window of the buffer FROM, in all frames.
Each window keeps its start, its point and its dedicated flag."
  (dolist (window (get-buffer-window-list from nil t))
    (let ((start (window-start window))
          (point (window-point window))
          (dedicated (window-dedicated-p window)))
      (set-window-dedicated-p window nil)
      (set-window-buffer window to)
      (claude-code-ide--set-window-view window start point)
      (set-window-dedicated-p window dedicated))))

(defun claude-code-ide--keep-stopped-buffer (buffer session)
  "Keep a read-only copy of BUFFER, the terminal of the stopped SESSION.
The copy has the text and the faces of BUFFER, its folder, the name
of BUFFER with the suffix \" [stopped]\", and the windows of BUFFER.
The text loses the properties that act, such as the keymaps of links.
The caller kills BUFFER after it, as before, so that the terminal and
the CLI end.  A copy is a new buffer, because a terminal mode can
forbid a change of its major mode (vterm does).  Return the copy, or
nil after an error, which a message reports: the stop goes on.  A
second call for SESSION returns the copy of the first call."
  (or (claude-code-ide--stopped-buffer-of session)
      (let ((copy nil))
        (condition-case err
            (let ((position (with-current-buffer buffer (point))))
              (claude-code-ide--flush-terminal-output buffer)
              (setq copy (generate-new-buffer (concat (buffer-name buffer) " [stopped]")))
              (with-current-buffer copy
                ;; The text of a terminal can be read-only (eat marks it so)
                (let ((inhibit-read-only t))
                  (insert-buffer-substring buffer)
                  (remove-list-of-text-properties
                   (point-min) (point-max)
                   '(keymap local-map mouse-face help-echo button category follow-link
                            field read-only intangible cursor-intangible pointer
                            modification-hooks insert-in-front-hooks insert-behind-hooks
                            cursor-sensor-functions point-entered point-left)))
                (claude-code-ide-stopped-mode)
                (setq default-directory (buffer-local-value 'default-directory buffer))
                (setq-local claude-code-ide--stopped-project
                            (claude-code-ide-mcp-session-project-dir session))
                (setq-local claude-code-ide--stopped-slot
                            (claude-code-ide-mcp-session-window-slot session))
                (setq-local claude-code-ide--stopped-instance-id
                            (when-let* ((instance (claude-code-ide-instance-of-session session)))
                              (claude-code-ide-instance-id instance)))
                (setq header-line-format
                      (format "Stopped at %s: the CLI ended.  %s%s closes this buffer."
                              (format-time-string "%H:%M")
                              (if (claude-code-ide--output-not-drawn-p buffer)
                                  "The terminal had output that it did not draw, so this copy can be incomplete.  "
                                "")
                              (substitute-command-keys "\\[kill-buffer]")))
                (goto-char (min position (point-max))))
              (claude-code-ide--move-windows buffer copy)
              ;; A copy is a Claude window: a new tab must not clone it,
              ;; also after the stop of the last instance
              (when (boundp 'tab-bar-tab-post-open-functions)
                (add-hook 'tab-bar-tab-post-open-functions
                          #'claude-code-ide--strip-new-tab-claude-windows))
              (setf (claude-code-ide-mcp-session-stopped-buffer session) copy)
              copy)
          (error
           (message "Cannot keep the buffer of %s: %s"
                    (claude-code-ide--session-display-name session)
                    (error-message-string err))
           (when (buffer-live-p copy)
             (claude-code-ide--move-windows copy buffer)
             (let ((kill-buffer-query-functions nil))
               (kill-buffer copy)))
           nil)))))

(defun claude-code-ide--drop-stopped-buffer (buffer session)
  "Undo the copy of BUFFER for SESSION: its terminal did not go.
For a kill of BUFFER that was refused or quit."
  (when-let* ((copy (claude-code-ide--stopped-buffer-of session)))
    (claude-code-ide--move-windows copy buffer)
    (setf (claude-code-ide-mcp-session-stopped-buffer session) nil)
    (let ((kill-buffer-query-functions nil))
      (kill-buffer copy))))

;;;###autoload
(defun claude-code-ide-kill-stopped-buffers (&optional directory all-projects report)
  "Kill the buffers that stopped instances left in the project DIRECTORY.
DIRECTORY defaults to the current project.  With a prefix argument
ALL-PROJECTS, kill those of all projects.  The buffers of running
instances stay.  REPORT non-nil (as interactively) shows the number in
the echo area.  Return the number of killed buffers."
  (interactive (list nil current-prefix-arg t))
  (let* ((directory (and (not all-projects)
                         (file-name-as-directory
                          (expand-file-name
                           (or directory (claude-code-ide--get-working-directory))))))
         (count 0))
    (dolist (buffer (buffer-list))
      (let ((project (buffer-local-value 'claude-code-ide--stopped-project buffer)))
        (when (and project
                   (or all-projects
                       (equal (file-name-as-directory (expand-file-name project)) directory)))
          (let ((kill-buffer-query-functions nil))
            (when (kill-buffer buffer)
              (setq count (1+ count)))))))
    (when report
      (message "Killed %d stopped buffer%s" count (if (= count 1) "" "s")))
    count))

(defun claude-code-ide--cleanup-session (session &optional buffer-dying)
  "Clean up all state of SESSION when its Claude instance exits.
Idempotent per session: the sentinel, the terminal's kill-buffer hook
and the kill-emacs sweep can all arrive here, and overlapping teardowns
of SIBLING sessions must still proceed — a global in-progress flag
would silently skip them.

BUFFER-DYING non-nil means we were called from the terminal buffer's
own `kill-buffer-hook', so the buffer must NOT be killed again: a
nested kill would destroy it before the backend's remaining kill hooks
run, leaving them to fire on a dead buffer (ghostel's native-process
hook signals wrong-type-argument that way)."
  (when (and session
             (not (claude-code-ide-mcp-session-cleanup-done session)))
    (setf (claude-code-ide-mcp-session-cleanup-done session) t)
    ;; A CLI that still runs here is being ended by Emacs (buffer kill,
    ;; stop command), and so is one that exits in a soft stop; otherwise
    ;; it ended on its own
    (let ((process (claude-code-ide-mcp-session-process session)))
      (claude-code-ide--run-session-hook
       'claude-code-ide-session-end-functions session
       (if (and process
                (or (process-live-p process)
                    (process-get process 'claude-code-ide--stopping)))
           'killed
         'exited))
      ;; The stop is over: the inbox delivery is no longer held
      (claude-code-ide--end-soft-stop process))
    ;; End the CLI and its background work before the buffer goes.  The
    ;; soft end gives the CLI time to stop its background shells, and
    ;; the recorded process groups that still run are ended after it.
    ;; At the quit, the stop of all CLIs came before.
    (when-let* (((fboundp 'claude-code-ide-process-stop))
                ((not claude-code-ide--quit-stopped-processes))
                (instance (claude-code-ide-instance-of-session session))
                (process (claude-code-ide-mcp-session-process session)))
      (condition-case err
          (cond
           ((not (process-live-p process))
            ;; The CLI ended by itself: what it left running was its choice
            (claude-code-ide-process-untrack instance))
           (buffer-dying
            ;; Inside kill-buffer-hook: the buffer kill sends SIGHUP next
            (claude-code-ide-process-stop-later instance :process process :scan nil))
           (t
            (claude-code-ide-process-stop instance :process process :scan nil)))
        (error
         (message "Error stopping the processes of %s: %s"
                  (claude-code-ide--session-display-name session)
                  (error-message-string err)))))
    ;; The MCP config file holds the secrets of this launch
    (claude-code-ide--delete-mcp-config-file
     (claude-code-ide-mcp-session-session-id session))
    ;; Close this session's open diffs first; their deferred verdicts can
    ;; never be delivered once the instance is gone, and the ediff
    ;; buffers/window configs would otherwise be orphaned
    (when-let* ((active-diffs (claude-code-ide-mcp-session-active-diffs session)))
      (let (tab-names)
        (maphash (lambda (tab-name _diff-info) (push tab-name tab-names))
                 active-diffs)
        (dolist (tab-name tab-names)
          (condition-case err
              (claude-code-ide-mcp--cleanup-diff tab-name session)
            (error
             (claude-code-ide-debug "Error cleaning up diff %s: %s" tab-name err))))))
    ;; Stop this instance's MCP server (closes the websocket server,
    ;; removes its lockfile, deregisters it).  Best effort: a failure
    ;; here must not wedge the session half-cleaned.
    (condition-case err
        (claude-code-ide-mcp--stop-session session)
      (error
       (claude-code-ide-debug "Error stopping MCP session during cleanup: %s" err)))
    ;; Remove global advice and hooks when the last instance is gone.
    ;; Advice removal ignores the current customization values — they may
    ;; have changed since installation, and removing uninstalled advice is
    ;; a harmless no-op.
    (when (= (hash-table-count claude-code-ide-mcp--sessions) 0)
      (remove-hook 'window-selection-change-functions
                   #'claude-code-ide--note-window-selection)
      ;; A new tab must not clone a copy either: the hook stays while a
      ;; copy lives, and a copy made after this point adds it again
      (when (and (boundp 'tab-bar-tab-post-open-functions)
                 (not (claude-code-ide--stopped-buffers-p)))
        (remove-hook 'tab-bar-tab-post-open-functions
                     #'claude-code-ide--strip-new-tab-claude-windows))
      (pcase-dolist (`(,_backend ,fn . ,advice) claude-code-ide--reflow-advice)
        (when (fboundp fn)
          (advice-remove fn advice)))
      (when (fboundp 'vterm--filter)
        (advice-remove 'vterm--filter #'claude-code-ide--vterm-smart-renderer)))
    ;; Notify MCP tools server about session end
    (claude-code-ide-mcp-server-session-ended
     (claude-code-ide-mcp-session-session-id session))
    ;; Kill this session's own terminal buffer, after a read-only copy
    ;; of it (`claude-code-ide-keep-stopped-buffers').  Never a name
    ;; lookup: the canonical name could resolve to a sibling instance's
    ;; buffer.
    (let ((buffer (claude-code-ide-mcp-session-buffer session)))
      (when (and buffer (buffer-live-p buffer) (not buffer-dying))
        (when claude-code-ide-keep-stopped-buffers
          (claude-code-ide--keep-stopped-buffer buffer session))
        (let ((kill-buffer-hook nil) ; Disable hooks to prevent recursion
              (kill-buffer-query-functions nil)) ; Don't ask for confirmation
          (kill-buffer buffer))
        ;; The kill above ran with hooks disabled, so the backend never got
        ;; a chance to terminate the CLI process — do it explicitly.  When
        ;; BUFFER-DYING, the backend's own kill hooks handle the process.
        (let ((process (claude-code-ide-mcp-session-process session)))
          (when (and process (process-live-p process))
            (ignore-errors (delete-process process)))))
      ;; Repoint the global MRU when it pointed at the killed buffer
      (when (eq claude-code-ide--last-accessed-buffer buffer)
        (setq claude-code-ide--last-accessed-buffer
              (cl-loop for s in (claude-code-ide-mcp--active-sessions)
                       for b = (claude-code-ide-mcp-session-buffer s)
                       when (and b (buffer-live-p b)) return b))))
    ;; The descriptor goes last, so the end functions above can still
    ;; find it.  Its last generation stays known for a later launch.
    (when-let* ((instance (claude-code-ide-instance-of-session session)))
      (claude-code-ide-instance-unregister (claude-code-ide-instance-id instance)))
    (claude-code-ide-debug "Cleaned up %s session %s"
                           (claude-code-ide--session-provider-name session)
                           (claude-code-ide--session-display-name session))))

(defun claude-code-ide--session-provider-name (session)
  "Return the display name of the provider of SESSION's instance."
  (claude-code-ide--provider-display-name
   (if-let* ((instance (claude-code-ide-instance-of-session session)))
       (claude-code-ide-instance-provider instance)
     'claude)))

;;; CLI Detection

(defun claude-code-ide--detect-cli ()
  "Detect if Claude Code CLI is available."
  (let ((available (condition-case nil
                       (eq (call-process claude-code-ide-cli-path nil nil nil "--version") 0)
                     (error nil))))
    (setq claude-code-ide--cli-available available)))

(defun claude-code-ide--ensure-cli ()
  "Ensure Claude Code CLI is available.
Always re-detects to handle PATH changes during the Emacs session
\(e.g. after `exec-path-from-shell-initialize')."
  (claude-code-ide--detect-cli)
  claude-code-ide--cli-available)

;;; Commands

(defun claude-code-ide--toggle-existing-window (session)
  "Toggle visibility of SESSION's terminal window.
If the window is visible, it will be hidden.
If the window is not visible, it will be shown in a side window."
  (let* ((buffer (claude-code-ide-mcp-session-buffer session))
         (window (and buffer (get-buffer-window buffer))))
    (if window
        ;; Window is visible, hide it
        (progn
          ;; Track this instance as last accessed when closing
          (claude-code-ide--touch-session session)
          (delete-window window)
          (claude-code-ide-debug "Claude Code window hidden"))
      ;; Window is not visible, show it
      (progn
        (claude-code-ide--display-buffer-in-side-window buffer)
        ;; Update the original tab when showing the window
        (when (fboundp 'tab-bar--current-tab)
          (setf (claude-code-ide-mcp-session-original-tab session) (tab-bar--current-tab)))
        (claude-code-ide-debug "Claude Code window shown")))))

;;; MCP config files and secrets in logs
;;
;; Claude Code gets its MCP config in a private file, not as JSON on
;; its command line.  `ps' shows the command line of each process to
;; every local user, and the config holds the instance secret, the
;; coordinator credential and other header values.

(defcustom claude-code-ide-mcp-config-directory nil
  "Private folder for the MCP config files of Claude Code instances.
Claude Code gets its config with --mcp-config FILE, so that the
secrets of the config are not on its command line.  nil means the
folder claude-code-ide-<uid> in `temporary-file-directory'.  Emacs
makes the folder with mode 0700 and each file with mode 0600.  It
deletes each file when its instance ends and when Emacs quits."
  :type '(choice (const :tag "In the temporary folder" nil)
                 directory)
  :group 'claude-code-ide)

(defconst claude-code-ide--redacted "<redacted>"
  "Text that replaces a secret in the debug log.")

(defvar claude-code-ide--mcp-config-files nil
  "MCP config files that this Emacs wrote and did not delete yet.
An alist of (SESSION-ID . FILE).  A delete uses the file that was
written, also when the folder option changed since.")

(defvar claude-code-ide--mcp-config-fallback-directory nil
  "Private folder that this Emacs made because the usual folder failed.")

(defvar claude-code-ide--mcp-config-swept nil
  "Folders whose stale config files this Emacs already deleted.")

(defun claude-code-ide--mcp-config-directory ()
  "Return the folder of the MCP config files, as a directory name."
  (file-name-as-directory
   (expand-file-name
    (or claude-code-ide-mcp-config-directory
        (expand-file-name (format "claude-code-ide-%d" (user-uid))
                          temporary-file-directory)))))

(defun claude-code-ide--mcp-config-folder ()
  "Return the private folder for a new MCP config file, made if needed.
When `claude-code-ide--mcp-config-directory' cannot be used (it
belongs to another user, it is a link, or it cannot be made), use a
new folder from `make-temp-file' with mode 0700 instead, so that the
start of Claude Code does not fail."
  (condition-case err
      (claude-code-ide--ensure-private-directory (claude-code-ide--mcp-config-directory))
    (error
     (unless (and claude-code-ide--mcp-config-fallback-directory
                  (file-directory-p claude-code-ide--mcp-config-fallback-directory)
                  (not (file-symlink-p (directory-file-name
                                        claude-code-ide--mcp-config-fallback-directory))))
       (let ((dir (with-file-modes #o700 (make-temp-file "claude-code-ide-" t))))
         (set-file-modes dir #o700)
         (setq claude-code-ide--mcp-config-fallback-directory (file-name-as-directory dir))
         (message "%s; the MCP config files go to %s"
                  (error-message-string err) dir)))
     claude-code-ide--mcp-config-fallback-directory)))

(defun claude-code-ide--emacs-pid-live-p (pid)
  "Return non-nil when PID is this Emacs or another running Emacs."
  (or (= pid (emacs-pid))
      (let ((command (alist-get 'comm (process-attributes pid))))
        (and command (string-match-p "emacs" (downcase command))))))

(defun claude-code-ide--sweep-mcp-config-files (directory)
  "Delete the config files in DIRECTORY of Emacs processes that no longer run.
Each folder is swept once in this Emacs."
  (unless (member directory claude-code-ide--mcp-config-swept)
    (push directory claude-code-ide--mcp-config-swept)
    (dolist (file (directory-files directory t "\\`mcp-[0-9]+-[0-9a-f]+\\.json\\'"))
      (let ((pid (string-to-number (nth 1 (split-string (file-name-nondirectory file) "-")))))
        (unless (claude-code-ide--emacs-pid-live-p pid)
          (ignore-errors (delete-file file)))))))

(defun claude-code-ide--ensure-private-directory (directory)
  "Make DIRECTORY with mode 0700 when it is missing, and return it.
Signal an error when DIRECTORY is a symbolic link, is not a folder, or
belongs to another user.  A folder of this user that other users can
open gets mode 0700."
  (let ((dir (directory-file-name (expand-file-name directory))))
    (unless (or (file-exists-p dir) (file-symlink-p dir))
      (with-file-modes #o700
        (make-directory dir t)))
    (let ((attributes (file-attributes dir 'integer)))
      (cond
       ((file-symlink-p dir)
        (error "The MCP config folder %s is a symbolic link" dir))
       ((not (eq (file-attribute-type attributes) t))
        (error "The MCP config folder %s is not a folder" dir))
       ((/= (file-attribute-user-id attributes) (user-uid))
        (error "The MCP config folder %s belongs to another user" dir))
       ((/= 0 (logand (file-modes dir) #o077))
        (set-file-modes dir #o700))))
    (file-name-as-directory dir)))

(defun claude-code-ide--mcp-config-file-name (session-id)
  "Return the name, without folder, of the config file of SESSION-ID.
The name is fixed for SESSION-ID and this Emacs, so that a second
build of the same command gives the same file."
  (format "mcp-%d-%s.json" (emacs-pid)
          (substring (secure-hash 'sha256 (format "%s" session-id)) 0 16)))

(defun claude-code-ide--mcp-config-file (session-id)
  "Return the MCP config file of the MCP session SESSION-ID.
That is the file that this Emacs wrote for it, else its name in
`claude-code-ide--mcp-config-directory'."
  (or (cdr (assoc (format "%s" session-id) claude-code-ide--mcp-config-files))
      (expand-file-name (claude-code-ide--mcp-config-file-name session-id)
                        (claude-code-ide--mcp-config-directory))))

(defun claude-code-ide--write-mcp-config-file (session-id text)
  "Write TEXT, an MCP config, to the config file of SESSION-ID.
The file has mode 0600 from the start, in a private 0700 folder, and
the write is atomic.  A second write for SESSION-ID replaces the same
file.  The first write into a folder deletes the files of Emacs
processes that no longer run.  Return the file name."
  (let* ((key (format "%s" session-id))
         (known (cdr (assoc key claude-code-ide--mcp-config-files)))
         (dir (if (and known (file-directory-p (file-name-directory known)))
                  (file-name-directory known)
                (claude-code-ide--mcp-config-folder)))
         (file (or known
                   (expand-file-name (claude-code-ide--mcp-config-file-name session-id) dir)))
         (temp (progn
                 (claude-code-ide--sweep-mcp-config-files dir)
                 (let ((coding-system-for-write 'utf-8-unix))
                   (with-file-modes #o600
                     (make-temp-file (expand-file-name ".mcp-" dir) nil ".tmp" text))))))
    (condition-case err
        (progn
          (set-file-modes temp #o600)
          (rename-file temp file t))
      (error
       (ignore-errors (delete-file temp))
       (signal (car err) (cdr err))))
    (unless known
      (push (cons key file) claude-code-ide--mcp-config-files))
    file))

(defun claude-code-ide--delete-mcp-config-file (session-id)
  "Delete the MCP config file that this Emacs wrote for SESSION-ID."
  (when-let* ((cell (assoc (format "%s" session-id) claude-code-ide--mcp-config-files)))
    (ignore-errors (delete-file (cdr cell)))
    (setq claude-code-ide--mcp-config-files
          (delq cell claude-code-ide--mcp-config-files))))

(defun claude-code-ide--delete-all-mcp-config-files ()
  "Delete every MCP config file that this Emacs wrote."
  (dolist (cell claude-code-ide--mcp-config-files)
    (ignore-errors (delete-file (cdr cell))))
  (setq claude-code-ide--mcp-config-files nil))

(defun claude-code-ide--config-secrets (config)
  "Return the secret strings of the MCP CONFIG.
They are the value of each header of each server, and the secret part
of a URL path /mcp/<id>/<secret>."
  (let ((secrets '()))
    (dolist (server (alist-get 'mcpServers config))
      (let ((settings (cdr-safe server)))
        (when (consp settings)
          (dolist (header (alist-get 'headers settings))
            (when (consp header)
              (push (format "%s" (cdr header)) secrets)))
          (when-let* ((url (alist-get 'url settings))
                      ((stringp url))
                      ((string-match "/mcp/[^/]+/\\([^/?#]+\\)" url)))
            (push (match-string 1 url) secrets)))))
    (cl-remove-if (lambda (secret) (< (length secret) 4))
                  (delete-dups secrets))))

(defun claude-code-ide--session-secrets (session-id)
  "Return the secret strings of the MCP config of SESSION-ID, or nil."
  (ignore-errors
    (claude-code-ide--config-secrets
     (claude-code-ide-mcp-server-get-config session-id))))

(defun claude-code-ide--redact (text secrets)
  "Return TEXT with each string of SECRETS replaced by a marker."
  (let ((case-fold-search nil))
    (dolist (secret secrets)
      (setq text (replace-regexp-in-string (regexp-quote secret)
                                           claude-code-ide--redacted text t t))))
  text)

(defun claude-code-ide--redact-command (command secrets)
  "Return the shell COMMAND for the log, with SECRETS replaced.
The words are compared after the shell quoting is removed, so that a
secret that the quoting changed is still found."
  (if (null secrets)
      command
    (combine-and-quote-strings
     (mapcar (lambda (word) (claude-code-ide--redact word secrets))
             (claude-code-ide--split-command-line command)))))

(defun claude-code-ide--build-claude-command (&optional continue resume session-id
                                                        extra-args prompt)
  "Build the Claude command with optional flags.
If CONTINUE is non-nil, add the -c flag.
If RESUME is non-nil, add the -r flag.
If SESSION-ID is provided, it's included in the MCP server URL path.
If `claude-code-ide-cli-debug' is non-nil, add the -d flag.
If `claude-code-ide-system-prompt' is non-nil, add the
--append-system-prompt flag.
Additional flags from `claude-code-ide-cli-extra-flags' are also included,
followed by EXTRA-ARGS, a list of strings that are shell-quoted here.
PROMPT, when non-nil, goes last after \"--\", so that no option with
several values (such as --allowedTools) takes it as a value."
  (let ((claude-cmd claude-code-ide-cli-path))
    ;; Add debug flag if enabled
    (when claude-code-ide-cli-debug
      (setq claude-cmd (concat claude-cmd " -d")))
    ;; Add resume flag if requested
    (when resume
      (setq claude-cmd (concat claude-cmd " -r")))
    ;; Add continue flag if requested
    (when continue
      (setq claude-cmd (concat claude-cmd " -c")))
    ;; Add append-system-prompt flag with Emacs context
    (let ((emacs-prompt "IMPORTANT: Connected to Emacs via claude-code-ide.el integration. Emacs uses mixed coordinates: Lines: 1-based (line 1 = first line), Columns: 0-based (column 0 = first column). Example: First character in file is at line 1, column 0. Available: xref (LSP), tree-sitter, imenu, project.el, flycheck/flymake diagnostics. Context-aware with automatic project/file/selection tracking.")
          (combined-prompt nil))
      ;; Always include the Emacs-specific prompt
      (setq combined-prompt emacs-prompt)
      ;; Append user's custom prompt if set
      (when claude-code-ide-system-prompt
        (setq combined-prompt (concat combined-prompt "\n\n" claude-code-ide-system-prompt)))
      ;; Add the combined prompt to the command
      (setq claude-cmd (concat claude-cmd " --append-system-prompt "
                               (shell-quote-argument combined-prompt))))
    ;; Add any extra flags
    (when (and claude-code-ide-cli-extra-flags
               (not (string-empty-p claude-code-ide-cli-extra-flags)))
      (setq claude-cmd (concat claude-cmd " " claude-code-ide-cli-extra-flags)))
    (dolist (arg extra-args)
      (setq claude-cmd (concat claude-cmd " " (shell-quote-argument arg))))
    ;; Add MCP tools config if enabled.  It goes in a private file, so
    ;; that its secrets are not on the command line, which ps shows.
    (when (claude-code-ide-mcp-server-ensure-server)
      (when-let* ((config (claude-code-ide-mcp-server-get-config session-id)))
        (let* ((json-str (json-encode config))
               (file (claude-code-ide--write-mcp-config-file session-id json-str)))
          (claude-code-ide-debug "MCP tools config in %s: %s" file
                                 (claude-code-ide--redact
                                  json-str (claude-code-ide--config-secrets config)))
          (setq claude-cmd (concat claude-cmd " --mcp-config "
                                   (shell-quote-argument file)))
          ;; Add allowedTools flag if configured
          (let ((allowed-tools
                 (cond
                  ;; Auto mode: get all emacs-tools names
                  ((eq claude-code-ide-mcp-allowed-tools 'auto)
                   (mapconcat 'identity (claude-code-ide-mcp-server-get-tool-names "mcp__emacs-tools__") " "))
                  ;; List of specific tools
                  ((listp claude-code-ide-mcp-allowed-tools)
                   (mapconcat 'identity claude-code-ide-mcp-allowed-tools " "))
                  ;; String pattern or nil
                  (t claude-code-ide-mcp-allowed-tools))))
            (when allowed-tools
              (setq claude-cmd (concat claude-cmd " --allowedTools " allowed-tools)))))))
    (when prompt
      (setq claude-cmd (concat claude-cmd " -- " (shell-quote-argument prompt))))
    claude-cmd))

(defun claude-code-ide--terminal-position-keeper (window-list)
  "Maintain stable terminal view position across window switches.
WINDOW-LIST contains windows requiring position synchronization.
Implements intelligent scroll management to preserve user context
when navigating between terminal and other buffers."
  (dolist (win window-list)
    (if (eq win 'buffer)
        ;; Direct buffer point update
        (goto-char (eat-term-display-cursor eat-terminal))
      ;; Window-specific position management
      (unless buffer-read-only  ; Skip when terminal is in navigation mode
        (let ((terminal-point (eat-term-display-cursor eat-terminal)))
          ;; Update window point to match terminal state
          (set-window-point win terminal-point)
          ;; Apply smart positioning strategy
          (cond
           ;; Terminal at bottom: maintain bottom alignment for active prompts
           ((>= terminal-point (- (point-max) 2))
            (with-selected-window win
              (goto-char terminal-point)
              (recenter -1)))  ; Pin to bottom
           ;; Terminal out of view: restore visibility
           ((not (pos-visible-in-window-p terminal-point win))
            (with-selected-window win
              (goto-char terminal-point)
              (recenter)))))))))

(defun claude-code-ide--split-command-line (command-string)
  "Split COMMAND-STRING into words as a POSIX shell does, without operators.
Whitespace separates words; a backslash quotes the next character; single
quotes keep their text as it is; double quotes keep their text, except
that a backslash quotes \\, \", $ and `.  The characters ;, & and | are
plain characters, unlike in `split-string-shell-command', which drops the
text before them even when they are quoted."
  (let ((words '())
        (chars '())
        (in-word nil)
        (i 0)
        (n (length command-string)))
    (while (< i n)
      (let ((char (aref command-string i)))
        (cond
         ((memq char '(?\s ?\t ?\n))
          (when in-word
            (push (apply #'string (nreverse chars)) words)
            (setq chars '() in-word nil))
          (cl-incf i))
         ((eq char ?\\)
          (setq in-word t)
          (when (< (1+ i) n) (push (aref command-string (1+ i)) chars))
          (cl-incf i 2))
         ((eq char ?')
          (let ((end (or (cl-position ?' command-string :start (1+ i)) n)))
            (setq in-word t)
            (dolist (c (string-to-list (substring command-string (1+ i) end)))
              (push c chars))
            (setq i (1+ end))))
         ((eq char ?\")
          (setq in-word t)
          (cl-incf i)
          (while (and (< i n) (not (eq (aref command-string i) ?\")))
            (if (and (eq (aref command-string i) ?\\)
                     (< (1+ i) n)
                     (memq (aref command-string (1+ i)) '(?\\ ?\" ?$ ?`)))
                (progn (push (aref command-string (1+ i)) chars) (cl-incf i 2))
              (push (aref command-string i) chars)
              (cl-incf i)))
          (cl-incf i))
         (t (setq in-word t) (push char chars) (cl-incf i)))))
    (when in-word (push (apply #'string (nreverse chars)) words))
    (nreverse words)))

(defun claude-code-ide--parse-command-string (command-string)
  "Parse a command string into (program . args) for terminal exec APIs.
COMMAND-STRING is a shell command line to parse.
Returns a cons cell (program . args) where program is the executable
and args is a list of arguments."
  (let ((parts (claude-code-ide--split-command-line command-string)))
    (cons (car parts) (cdr parts))))

(defun claude-code-ide--resolve-program (program)
  "Return an absolute path for PROGRAM when it resolves locally.
A bare name is looked up via `exec-path'; a name with a directory
component is expanded relative to `default-directory'.  Returns
PROGRAM unchanged when the lookup fails, leaving the missing
executable for the terminal backend to report.

Ghostel's native PTY path (ghostel 0.35.x) execs PROGRAM against the
raw process environment, whose PATH can be missing `exec-path'
entries that the rest of the package resolves against; passing an
absolute path sidesteps that lookup."
  (or (if (file-name-directory program)
          (expand-file-name program)
        (executable-find program))
      program))


(defun claude-code-ide--cli-environment (port)
  "Return the environment entries that the CLI gets in front of Emacs's own.
PORT is the MCP server port.  Each name of
`claude-code-ide-cli-environment-unset' is an entry without \"=\",
which removes that variable from the CLI's environment."
  (append (cl-remove-if (lambda (name) (string-match-p "=" name))
                        claude-code-ide-cli-environment-unset)
          (list (format "CLAUDE_CODE_SSE_PORT=%d" port)
                "TERM_PROGRAM=emacs"
                "FORCE_CODE_TERMINAL=true")
          (when claude-code-ide-no-flicker
            (list "CLAUDE_CODE_NO_FLICKER=1"))))

(defun claude-code-ide--create-terminal-session (buffer-name working-dir port continue resume session-id
                                                             &optional extra-args prompt launch-fn)
  "Create a new terminal session for Claude Code.
BUFFER-NAME is the name for the terminal buffer.
WORKING-DIR is the working directory.
PORT is the MCP server port.
CONTINUE is whether to continue the most recent conversation.
RESUME is whether to resume a previous conversation.
SESSION-ID is the unique identifier for this session.
EXTRA-ARGS and PROMPT go to `claude-code-ide--build-claude-command'.
LAUNCH-FN, when non-nil, replaces that command and the environment:
it is called without arguments once the backend is ready, and returns
the (:command STRING :environment LIST) of a provider's launch.

Returns a cons cell of (buffer . process) on success.
Signals an error if terminal fails to initialize."
  ;; Ensure terminal backend is available before proceeding
  (claude-code-ide--terminal-ensure-backend)
  (let* ((launch (and launch-fn (funcall launch-fn)))
         (claude-cmd (if launch
                         (plist-get launch :command)
                       (claude-code-ide--build-claude-command continue resume session-id
                                                              extra-args prompt)))
         (default-directory working-dir)
         (env-vars (if launch
                       (plist-get launch :environment)
                     (claude-code-ide--cli-environment port))))
    ;; Log the command for debugging, without the secrets of the MCP
    ;; config (a provider can put them on its command line)
    (claude-code-ide-debug "Starting the CLI with command: %s"
                           (claude-code-ide--redact-command
                            claude-cmd (claude-code-ide--session-secrets session-id)))
    (claude-code-ide-debug "Working directory: %s" working-dir)
    (when port
      (claude-code-ide-debug "Environment: CLAUDE_CODE_SSE_PORT=%d" port))
    (claude-code-ide-debug "Session ID: %s" session-id)
    (claude-code-ide-debug "Terminal backend: %s" claude-code-ide-terminal-backend)

    ;; A buffer created here is unowned until this function returns: the
    ;; session's buffer slot is still nil, so the caller's error path could
    ;; never reap it.  Track it and destroy it if construction fails.
    (let ((created-buffer nil))
      (condition-case err
          (cond
           ;; vterm backend
           ((eq claude-code-ide-terminal-backend 'vterm)
            (let* ((vterm-buffer-name buffer-name)
                   ;; Set vterm-shell to run Claude directly
                   (vterm-shell claude-cmd)
                   ;; vterm uses vterm-environment for passing env vars
                   (vterm-environment (append env-vars vterm-environment)))
              ;; Create vterm buffer without switching to it
              (let ((buffer (save-window-excursion
                              (vterm vterm-buffer-name))))
                (setq created-buffer buffer)
                ;; Check if vterm successfully created a buffer
                (unless buffer
                  (error "Failed to create vterm buffer.  Please ensure vterm is properly installed and compiled"))
                ;; Configure vterm buffer for optimal performance
                (with-current-buffer buffer
                  (claude-code-ide--configure-vterm-buffer))
                ;; Get the process that vterm created
                (let ((process (get-buffer-process buffer)))
                  (unless process
                    (error "Failed to get vterm process.  The vterm module may not be compiled correctly"))
                  ;; Check if buffer is still alive
                  (unless (buffer-live-p buffer)
                    (error "Vterm buffer was killed during initialization"))
                  (cons buffer process)))))

           ;; eat backend
           ((eq claude-code-ide-terminal-backend 'eat)
            (let* ((buffer (get-buffer-create buffer-name))
                   (eat-term-name "xterm-256color")
                   ;; Parse command string into program and args
                   (cmd-parts (claude-code-ide--parse-command-string claude-cmd))
                   (program (car cmd-parts))
                   (args (cdr cmd-parts)))
              (setq created-buffer buffer)
              (with-current-buffer buffer
                ;; Set up eat mode
                (unless (eq major-mode 'eat-mode)
                  (eat-mode))
                ;; Configure position preservation if enabled
                (when claude-code-ide-eat-preserve-position
                  (setq-local eat--synchronize-scroll-function
                              #'claude-code-ide--terminal-position-keeper))
                ;; Prepend our env vars to the buffer-local process-environment
                (setq-local process-environment
                            (append env-vars process-environment))
                (eat-exec buffer buffer-name program nil args)
                ;; Get the process
                (let ((process (get-buffer-process buffer)))
                  (unless process
                    (error "Failed to create eat process.  Please ensure eat is properly installed"))
                  ;; A stop kills the buffer; it must not ask whether to
                  ;; kill the running process (as the vterm setup does)
                  (set-process-query-on-exit-flag process nil)
                  (cons buffer process)))))

           ;; ghostel backend
           ((eq claude-code-ide-terminal-backend 'ghostel)
            (let* ((cmd-parts (claude-code-ide--parse-command-string claude-cmd))
                   (program (claude-code-ide--resolve-program (car cmd-parts)))
                   (args (cdr cmd-parts))
                   (buffer nil))
              (when-let* ((stale-buffer (get-buffer buffer-name)))
                ;; A buffer with a live session backpointer is a running sibling
                ;; instance, not a stale leftover — never kill it.
                (when (claude-code-ide--buffer-session stale-buffer)
                  (error "Buffer %s already belongs to a running Claude Code instance"
                         buffer-name))
                (kill-buffer stale-buffer))
              (setq buffer (get-buffer-create buffer-name))
              (setq created-buffer buffer)
              (unless (buffer-live-p buffer)
                (error "Failed to create ghostel buffer.  Please ensure ghostel is properly installed"))
              (with-current-buffer buffer
                (setq default-directory working-dir)
                (claude-code-ide--disable-ghostel-title-tracking)
                ;; Let `claude-code-ide--cleanup-session' be the single place that
                ;; kills the buffer.  Otherwise ghostel's sentinel kills the buffer
                ;; first, firing `kill-buffer-hook' → cleanup-session, and then our
                ;; wrapping sentinel runs cleanup-session a second time.
                (setq-local ghostel-kill-buffer-on-exit nil)
                (let* ((process-environment (append env-vars process-environment))
                       (process (ghostel-exec buffer program args)))
                  ;; `ghostel-exec' switches the buffer into `ghostel-mode', which
                  ;; resets buffer-local variables.
                  (claude-code-ide--disable-ghostel-title-tracking)
                  (setq-local ghostel-kill-buffer-on-exit nil)
                  ;; `ghostel-mode-hook' has run by now, so if `evil-ghostel-mode'
                  ;; is enabled it has already seeded `evil-ghostel--escape-mode'
                  ;; from the global default; override it for this buffer only.
                  (claude-code-ide--apply-ghostel-evil-escape)
                  (unless process
                    (error "Failed to create ghostel process.  Please ensure ghostel is properly installed"))
                  ;; A stop kills the buffer; it must not ask whether to
                  ;; kill the running process, whatever ghostel sets
                  (set-process-query-on-exit-flag process nil)
                  ;; Chain ghostel's own sentinel so its buffer-local timers,
                  ;; focus-change hook, and `ghostel-exit-functions' still run
                  ;; when `claude-code-ide--start-session' installs its own
                  ;; sentinel on top.  Without this, ghostel teardown is skipped.
                  (process-put process 'claude-code-ide--ghostel-sentinel
                               (process-sentinel process))
                  (cons buffer process)))))

           (t
            (error "Unknown terminal backend: %s" claude-code-ide-terminal-backend)))
        ((error quit)
         (when (and created-buffer (buffer-live-p created-buffer))
           (when-let* ((process (get-buffer-process created-buffer)))
             (ignore-errors (delete-process process)))
           (let ((kill-buffer-hook nil)
                 (kill-buffer-query-functions nil))
             (ignore-errors (kill-buffer created-buffer))))
         (signal (car err) (cdr err)))))))

;;; The claude provider
;;
;; The `claude' provider holds what is special to the Claude Code CLI.
;; Its operations call the functions above, so a start through the
;; provider gives the same command, environment and messages as before.

(declare-function claude-code-ide-session-registry-entry-create "claude-code-ide-session-registry")
(declare-function claude-code-ide-session-registry--transcript-file "claude-code-ide-session-registry" (entry))
(declare-function claude-code-ide-session-registry--transcript-title "claude-code-ide-session-registry" (file))
(declare-function claude-code-ide-session-registry--transcript-model "claude-code-ide-session-registry" (file))
(declare-function claude-code-ide-session-registry--claude-restore-flags "claude-code-ide-session-registry" (entry))
(declare-function claude-code-ide-session-registry--read-report "claude-code-ide-session-registry" (key))
(declare-function claude-code-ide-session-registry--report-transcript-path "claude-code-ide-session-registry" (report))
(declare-function claude-code-ide-session-registry--cli-session-of "claude-code-ide-session-registry" (session))
(declare-function claude-code-ide-session-registry--cli-session-session-id "claude-code-ide-session-registry" (cli))

(defconst claude-code-ide--claude-event-map
  '(("SessionStart" . session-start)
    ("SessionEnd" . session-end)
    ("UserPromptSubmit" . prompt-submit)
    ("PreToolUse" . tool-start)
    ("PostToolUse" . tool-end)
    ("PostToolUseFailure" . tool-end)
    ("PermissionRequest" . approval-request)
    ("Elicitation" . dialog-open)
    ("ElicitationResult" . dialog-close)
    ("Notification" . notification)
    ("Stop" . turn-end)
    ("StopFailure" . turn-failed)
    ("SubagentStart" . subagent-start)
    ("SubagentStop" . subagent-end))
  "Common event of each Claude Code hook event.")

(defun claude-code-ide--flags-model (flags)
  "Return the value of --model in the CLI flag string FLAGS, or nil."
  (let ((tokens (claude-code-ide--split-command-line (or flags "")))
        (model nil))
    (while tokens
      (let ((token (pop tokens)))
        (cond
         ((equal token "--model") (setq model (pop tokens)))
         ((string-prefix-p "--model=" token) (setq model (substring token 8))))))
    model))

(defun claude-code-ide--worktree-root (directory)
  "Return the top directory of the Git working tree of DIRECTORY, or `unknown'."
  (if-let* ((root (and (stringp directory)
                       (locate-dominating-file directory ".git"))))
      (file-name-as-directory (expand-file-name root))
    'unknown))

(defun claude-code-ide--terminal-submit (buffer text)
  "Type TEXT into the terminal BUFFER and press return.
Return non-nil when BUFFER is live."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (claude-code-ide--terminal-send-string text)
      ;; Small delay to ensure prompt text is processed before sending return
      (sit-for 0.1)
      (claude-code-ide--terminal-send-return))
    t))

(defun claude-code-ide--stop-session (session)
  "End SESSION, without a wait.
With `claude-code-ide-keep-stopped-buffers' and the process file, end
the CLI with the soft end of its provider, from timers, as the source
of a handover ends.  The buffer stays the terminal of SESSION until the
CLI exits; then the cleanup of the sentinel makes the read-only copy,
with all the output, and kills the buffer.  When the stop ends, or
after `claude-code-ide--soft-stop-limit' seconds, and the CLI still
runs, kill the buffer after a copy.  Else kill the terminal
buffer at once, after a copy when the option is on, or clean SESSION
up when it has no buffer.  A second stop while the first one runs
only logs that SESSION is already stopping."
  (let* ((buffer (claude-code-ide-mcp-session-buffer session))
         (process (claude-code-ide-mcp-session-process session))
         (instance (claude-code-ide-instance-of-session session)))
    (cond
     ((not (and buffer (buffer-live-p buffer)))
      (claude-code-ide--cleanup-session session))
     ((and claude-code-ide-keep-stopped-buffers
           (fboundp 'claude-code-ide-process-stop-later)
           instance process (process-live-p process))
      (if (process-get process 'claude-code-ide--stopping)
          (claude-code-ide-log "%s is already stopping"
                               (claude-code-ide--session-display-name session))
        (claude-code-ide--soft-stop session buffer process instance)))
     (t
      (claude-code-ide--kill-terminal-buffer buffer session)))))

(defun claude-code-ide--soft-stop (session buffer process instance)
  "End SESSION with the soft end of its provider, from timers.
BUFFER is its terminal, PROCESS the terminal process, INSTANCE its
descriptor.  The process property `claude-code-ide--stopping' marks
the stop, and the inbox delivery to INSTANCE is held, so that no
queued prompt goes into the CLI that exits.  The stop ends at the end
of the stop job or at the limit, whichever comes first.  When the CLI
still runs then, kill BUFFER after a copy; a kill that was refused or
quit undoes the stop (`claude-code-ide--end-soft-stop')."
  (let* ((limit nil)
         (finished nil)
         (finish
          (lambda (&rest _)
            (unless finished
              (setq finished t)
              (when (timerp limit) (cancel-timer limit))
              (unwind-protect
                  ;; The CLI did not exit, or its sentinel did not run
                  (unless (claude-code-ide-mcp-session-cleanup-done session)
                    (claude-code-ide--kill-terminal-buffer buffer session))
                (unless (claude-code-ide-mcp-session-cleanup-done session)
                  (claude-code-ide--end-soft-stop process)))))))
    (process-put process 'claude-code-ide--stopping t)
    ;; A hold of another owner, such as a handover, stays its own
    (let ((id (claude-code-ide-instance-id instance)))
      (when (and (fboundp 'claude-code-ide-control-hold)
                 (not (claude-code-ide-control-held-p id)))
        (claude-code-ide-control-hold id)
        (process-put process 'claude-code-ide--stop-hold id)))
    ;; The job can wait long, for example for the background groups of
    ;; the CLI; the old stop, a buffer kill, comes after a limit.  The
    ;; limit comes first, so that it holds also when the job fails
    (setq limit (run-at-time (claude-code-ide--soft-stop-limit) nil finish))
    (condition-case err
        (claude-code-ide-process-stop-later
         instance :process process :soft-end nil :scan nil :callback finish)
      (error
       (message "Cannot end %s softly: %s"
                (claude-code-ide--session-display-name session)
                (error-message-string err))
       (funcall finish)))))

(defun claude-code-ide--end-soft-stop (process)
  "End the mark of a soft stop on PROCESS, and the inbox hold of the stop.
For a stop that ended, or that a refused kill undid."
  (when (processp process)
    (process-put process 'claude-code-ide--stopping nil)
    (when-let* ((id (process-get process 'claude-code-ide--stop-hold)))
      (process-put process 'claude-code-ide--stop-hold nil)
      (when (fboundp 'claude-code-ide-control-release)
        (claude-code-ide-control-release id)))))

(defun claude-code-ide--soft-stop-limit ()
  "Return the seconds after which a soft stop kills the terminal buffer.
One second after the wait of the stop for the soft end."
  (1+ (if (boundp 'claude-code-ide-process-stop-timeout)
          claude-code-ide-process-stop-timeout
        5)))

(defun claude-code-ide--kill-terminal-buffer (buffer session)
  "Kill BUFFER, the terminal of SESSION, after a copy when the option is on.
The buffer kill hook cleans up SESSION and ends its CLI."
  (when (buffer-live-p buffer)
    (when claude-code-ide-keep-stopped-buffers
      (claude-code-ide--keep-stopped-buffer buffer session))
    (unwind-protect
        (kill-buffer buffer)
      ;; A kill that was refused or quit leaves the instance: show its
      ;; terminal again in place of the copy
      (when (buffer-live-p buffer)
        (claude-code-ide--drop-stopped-buffer buffer session)))))

(defun claude-code-ide--claude-detect (&optional with-version)
  "Find the Claude Code CLI; with WITH-VERSION, read its version too.
Return (:available BOOL :program PATH :version STRING-OR-unknown)."
  (let* ((available (claude-code-ide--ensure-cli))
         (version (when (and available with-version)
                    (ignore-errors
                      (with-temp-buffer
                        (call-process claude-code-ide-cli-path nil t nil "--version")
                        (string-trim (buffer-string)))))))
    (list :available (and available t)
          :program claude-code-ide-cli-path
          :version (if (and (stringp version) (not (string-empty-p version)))
                       version
                     'unknown))))

(defun claude-code-ide--claude-launch (instance spec args)
  "Return the command and the environment that start INSTANCE as SPEC says.
The arguments of `claude-code-ide-cli-args-functions' are collected
here, so that only Claude Code gets them (the session registry adds
--session-id and --settings this way).  ARGS, the caller's own
arguments, come after them.  The start continues (-c), opens the
picker (-r) or resumes the conversation of SPEC's resume ID (--resume)
when SPEC asks for it.

The flags are SPEC's extra flags, else `claude-code-ide-cli-extra-flags'.
SPEC records the flags that the launch uses, and the descriptor gets
the model of their --model, so that the session registry stores both."
  (let* ((session (claude-code-ide-instance-session instance))
         (resume-id (claude-code-ide-start-spec-resume-id spec))
         (claude-code-ide-cli-extra-flags
          (or (claude-code-ide-start-spec-extra-flags spec) claude-code-ide-cli-extra-flags)))
    (setf (claude-code-ide-start-spec-extra-flags spec) claude-code-ide-cli-extra-flags
          (claude-code-ide-instance-model instance)
          (claude-code-ide-or-unknown
           (claude-code-ide--flags-model claude-code-ide-cli-extra-flags)))
    (claude-code-ide-instance-set-property
     instance :launch-note (and claude-code-ide-cli-debug "debug mode enabled"))
    (list :command (claude-code-ide--build-claude-command
                    (claude-code-ide-start-spec-continue spec)
                    (claude-code-ide-start-spec-resume spec)
                    (claude-code-ide-mcp-session-session-id session)
                    (append (when resume-id (list "--resume" resume-id))
                            (claude-code-ide--collect-cli-args session spec)
                            args)
                    (claude-code-ide-start-spec-prompt spec))
          :environment (claude-code-ide--cli-environment
                        (claude-code-ide-mcp-session-port session)))))

(defun claude-code-ide--claude-fork (instance spec args)
  "Return the command that starts INSTANCE in a fork of SPEC's resume ID.
The CLI gives the fork a new native ID.  ARGS are as for a launch."
  (unless (claude-code-ide-start-spec-resume-id spec)
    (error "A fork needs the native ID of the conversation to fork"))
  (claude-code-ide--claude-launch instance spec (append args (list "--fork-session"))))

(defun claude-code-ide--claude-submit-prompt (instance text)
  "Type TEXT into the terminal of INSTANCE and press return."
  (claude-code-ide--terminal-submit (claude-code-ide-instance-buffer instance) text))

(defun claude-code-ide--claude-stop (instance)
  "End the CLI of INSTANCE.  Return non-nil when INSTANCE had a session."
  (when-let* ((session (claude-code-ide-instance-session instance)))
    (claude-code-ide--stop-session session)
    t))

(defun claude-code-ide--claude-native-id (instance)
  "Return the CLI session ID of INSTANCE, or `unknown'.
The descriptor holds it when Emacs chose it, resumed it, or read the
CLI's report.  Else the file that the CLI process keeps in
~/.claude/sessions gives it, when the session registry is loaded."
  (or (claude-code-ide-known-or-nil (claude-code-ide-instance-native-id instance))
      (when-let* (((featurep 'claude-code-ide-session-registry))
                  (session (claude-code-ide-instance-session instance))
                  (cli (claude-code-ide-session-registry--cli-session-of session)))
        (claude-code-ide-session-registry--cli-session-session-id cli))
      'unknown))

(defun claude-code-ide--claude-status-events (_instance)
  "Return the hooks that report the status of an instance: none here.
Claude Code gets its status hooks in the --settings argument that
`claude-code-ide-session-registry-mode' adds; see
`claude-code-ide-session-registry-hook-functions'."
  nil)

(defun claude-code-ide--claude-map-event (provider-event _data)
  "Return the common event of the Claude Code hook event PROVIDER-EVENT."
  (or (cdr (assoc provider-event claude-code-ide--claude-event-map)) 'other))

(defun claude-code-ide--claude-mcp-setup (instance)
  "Return the MCP tools config of INSTANCE for --mcp-config, or nil."
  (when (claude-code-ide-mcp-server-ensure-server)
    (claude-code-ide-mcp-server-get-config
     (claude-code-ide-mcp-session-session-id (claude-code-ide-instance-session instance)))))

(defun claude-code-ide--claude-transcript (instance what)
  "Return WHAT of the transcript of INSTANCE, or `unknown'.
WHAT is `file', `title' or `model'."
  (require 'claude-code-ide-session-registry)
  (let* ((native (claude-code-ide-known-or-nil (claude-code-ide--claude-native-id instance)))
         (report (claude-code-ide-session-registry--read-report
                  (claude-code-ide-instance-id instance)))
         (entry (claude-code-ide-session-registry-entry-create
                 :key (claude-code-ide-instance-id instance)
                 :session-id native
                 :transcript-path (and report
                                       (claude-code-ide-session-registry--report-transcript-path report))
                 :project-dir (claude-code-ide-instance-project-root instance)))
         (file (claude-code-ide-session-registry--transcript-file entry)))
    (claude-code-ide-or-unknown
     (and file
          (pcase what
            ('file file)
            ('title (claude-code-ide-session-registry--transcript-title file))
            ('model (claude-code-ide-session-registry--transcript-model file))
            (_ (error "Unknown transcript value: %S" what)))))))

(defun claude-code-ide--claude-exit-message (exit-code spec program)
  "Return the message for a Claude Code CLI that ended with EXIT-CODE.
SPEC describes the start, and PROGRAM is the CLI that ran."
  (let ((continue (claude-code-ide-start-spec-continue spec))
        (resume (claude-code-ide-start-spec-resume spec)))
    (cond
     ((= exit-code 127)
      (format "Claude Code CLI not found (exit 127).  Ensure '%s' is in your PATH.  In Emacs, try: M-x exec-path-from-shell-initialize"
              program))
     ((= exit-code 126)
      (format "Claude Code CLI '%s' was found but is not executable (exit 126).  Check file permissions"
              program))
     ((and (= exit-code 1) (or continue resume))
      (format "Claude could not %s (exit 1).  That conversation may already be running in the background.  Use M-x claude-code-ide for a new session, M-x claude-code-ide-resume to pick another, or run `claude agents' in a terminal to attach to the running one"
              (if continue "continue" "resume")))
     (t
      (format "Claude exited with error code %d" exit-code)))))

(defconst claude-code-ide--claude-provider
  (claude-code-ide-register-provider
   (claude-code-ide-provider-create
    :name 'claude
    :display-name "Claude Code"
    :buffer-name-prefix "claude-code"
    :detect #'claude-code-ide--claude-detect
    :launch #'claude-code-ide--claude-launch
    :resume #'claude-code-ide--claude-launch
    :fork #'claude-code-ide--claude-fork
    :submit-prompt #'claude-code-ide--claude-submit-prompt
    :stop #'claude-code-ide--claude-stop
    :native-id #'claude-code-ide--claude-native-id
    :status-events #'claude-code-ide--claude-status-events
    :map-event #'claude-code-ide--claude-map-event
    :mcp-setup #'claude-code-ide--claude-mcp-setup
    :transcript #'claude-code-ide--claude-transcript
    :exit-message #'claude-code-ide--claude-exit-message
    ;; Claude Code finds Emacs through the lock files in ~/.claude/ide/
    :ide-protocol t
    :restore-flags #'claude-code-ide-session-registry--claude-restore-flags))
  "The provider of the Claude Code CLI.")

(defun claude-code-ide--spec-provider (spec)
  "Return the provider that starts SPEC: its own, else the default one."
  (claude-code-ide-resolve-provider (and spec (claude-code-ide-start-spec-provider spec))))

(defun claude-code-ide--detect-or-fail (provider)
  "Return the program of PROVIDER's CLI, or signal a `user-error'."
  (let ((detected (claude-code-ide-provider-call provider 'detect)))
    (unless (plist-get detected :available)
      (user-error "%s CLI not available.  Please install it and ensure it's in PATH"
                  (claude-code-ide-provider-display-name provider)))
    (plist-get detected :program)))

(declare-function ghostel--native-child-pid "ghostel-module" (child))

(defun claude-code-ide--process-pid (process)
  "Return the PID of the CLI that PROCESS runs, or nil.
For the ghostel backend, PROCESS is a pipe, and the CLI is its native
child.  ghostel keeps the PID of the child in different places:
- up to 20261104: the process property `ghostel--native-pid';
- from 20261111: the child handle in the process property
  `ghostel--native-child', whose PID `ghostel--native-child-pid'
  gives;
- both: the buffer-local `ghostel--pid' of the terminal buffer.
Else the PID is that of PROCESS."
  (when (processp process)
    (let ((pid (or (process-get process 'ghostel--native-pid)
                   (when-let* ((child (process-get process 'ghostel--native-child))
                               ((fboundp 'ghostel--native-child-pid)))
                     (ignore-errors (ghostel--native-child-pid child)))
                   (when-let* ((buffer (process-buffer process))
                               ((buffer-live-p buffer))
                               ((local-variable-p 'ghostel--pid buffer)))
                     (buffer-local-value 'ghostel--pid buffer))
                   (process-id process))))
      (and (integerp pid) (> pid 0) pid))))

(defun claude-code-ide--start-session (&optional continue resume spec interactive)
  "Start a new Claude Code instance for the current project.
If CONTINUE is non-nil, start Claude with the -c (continue) flag.
If RESUME is non-nil, start Claude with the -r (resume) flag.

Always creates a new instance; a project may run any number of them
concurrently.  When the project already has instances (or with a
prefix argument), prompts for an optional instance name.

SPEC, a `claude-code-ide-start-spec', replaces CONTINUE, RESUME, the
current project and the prompt: the instance starts in its directory
with its instance name, or with the lowest free auto name when another
live instance has that name.

This function handles:
- CLI availability checking
- Dead session cleanup
- New session creation with a per-instance MCP server
- Process and buffer lifecycle management
- The instance descriptor and its launch generation

SPEC's provider, else `claude-code-ide-default-provider', checks the
CLI, builds the command and the environment, and words the exit
messages.  INTERACTIVE is non-nil when the user asked for this start
now; SPEC's `interactive' slot, when it is set, wins over it.  The
provider's operations see the value in the `interactive' slot of their
spec."
  (let* ((provider (claude-code-ide--spec-provider spec))
         (display (claude-code-ide-provider-display-name provider))
         ;; Only a CLI that speaks the IDE protocol gets a WebSocket
         ;; server and a lock file in ~/.claude/ide/
         (ide-protocol (claude-code-ide-provider-ide-protocol-p provider))
         ;; The CLI that the provider found; its exit messages name it
         (program (claude-code-ide--detect-or-fail provider))
         ;; Clean up any dead sessions first, and ensure the selected
         ;; terminal backend is available before starting MCP
         (_ready (progn (claude-code-ide--cleanup-dead-sessions)
                        (claude-code-ide--terminal-ensure-backend)))
         ;; Only the flags that SPEC itself gives.  Each provider's
         ;; launch adds the flags of its own options, and the model.
         (extra-flags (and spec (claude-code-ide-start-spec-extra-flags spec)))
         (fork (and spec (claude-code-ide-start-spec-fork spec)))
         (continue (if spec (claude-code-ide-start-spec-continue spec) continue))
         (resume (if spec (claude-code-ide-start-spec-resume spec) resume))
         (working-dir (if spec
                          (expand-file-name (claude-code-ide-start-spec-directory spec))
                        (claude-code-ide--get-working-directory)))
         (instance-name (if spec
                            (claude-code-ide--free-instance-name
                             working-dir (claude-code-ide-start-spec-instance-name spec))
                          (claude-code-ide--maybe-read-instance-name working-dir)))
         (launch (claude-code-ide-start-spec-create
                  :directory working-dir
                  :instance-name instance-name
                  :continue continue
                  :resume resume
                  :resume-id (and spec (claude-code-ide-start-spec-resume-id spec))
                  :extra-flags extra-flags
                  :prompt (and spec (claude-code-ide-start-spec-prompt spec))
                  :provider (claude-code-ide-provider-name provider)
                  :instance-id (or (and spec (claude-code-ide-start-spec-instance-id spec))
                                   (claude-code-ide-instance-new-id))
                  :last-generation (and spec (claude-code-ide-start-spec-last-generation spec))
                  :role (and spec (claude-code-ide-start-spec-role spec))
                  :fork fork
                  ;; A SPEC whose slot is set wins over INTERACTIVE
                  :interactive (and (or (and spec (claude-code-ide-start-spec-interactive spec))
                                        interactive)
                                    t)))
         (resume-id (claude-code-ide-start-spec-resume-id launch))
         (_fork-ok (when (and fork (not resume-id))
                     (user-error "A fork needs the native ID of the conversation to fork")))
         ;; The provider operation that builds the command
         (operation (cond (fork 'fork)
                          ((or continue resume resume-id) 'resume)
                          (t 'launch)))
         ;; A live instance may already own the base name — e.g. two
         ;; projects sharing a basename both render as *claude-code[proj]*.
         ;; Uniquify instead of clobbering or refusing.
         (buffer-name (let* ((claude-code-ide--naming-provider provider)
                             (base (claude-code-ide--instance-buffer-name working-dir instance-name))
                             (existing (get-buffer base)))
                        (if (and existing (claude-code-ide--buffer-session existing))
                            (generate-new-buffer-name base)
                          base)))
         (session-id (claude-code-ide--generate-session-id working-dir))
         (session nil)
         (instance nil)
         (prepared nil)
         (registered nil))
    (condition-case err
        (progn
          ;; Start this instance's IDE server (WebSocket and lock file),
          ;; or only its session record for a CLI without the protocol
          (setq session (if ide-protocol
                            (claude-code-ide-mcp-create-session working-dir session-id instance-name)
                          (claude-code-ide-mcp-create-session working-dir session-id instance-name
                                                              'no-ide-server)))
          (setf (claude-code-ide-mcp-session-window-slot session)
                (claude-code-ide--assign-window-slot working-dir))
          ;; The descriptor exists before the provider builds the command,
          ;; so the functions that add CLI arguments can find the instance
          (let ((instance-id (claude-code-ide-start-spec-instance-id launch)))
            (setq instance
                  (claude-code-ide-instance-register
                   (claude-code-ide-instance-create
                    :id instance-id
                    :provider (claude-code-ide-provider-name provider)
                    ;; A fork gets a new native ID, which the CLI reports later
                    :native-id (if fork 'unknown (claude-code-ide-or-unknown resume-id))
                    :display-name (claude-code-ide--session-display-name session)
                    :project-root working-dir
                    :worktree (claude-code-ide--worktree-root working-dir)
                    ;; Recorded only when the registration succeeds
                    :generation (claude-code-ide-instance-candidate-generation
                                 instance-id (claude-code-ide-start-spec-last-generation launch))
                    ;; The provider's launch sets the model of its flags
                    :model 'unknown
                    :role (claude-code-ide-start-spec-role launch)
                    :session session))))
          ;; Register with the MCP tools server BEFORE spawning the CLI so
          ;; an early /mcp/<session-id> request finds its context
          (claude-code-ide-mcp-server-session-started session-id working-dir nil)
          (setq registered t)
          ;; The last step before the spawn, for every provider
          (setq prepared t)
          (claude-code-ide--run-session-hook 'claude-code-ide-session-prepare-functions
                                             session launch)
          (let* ((port (claude-code-ide-mcp-session-port session))
                 (buffer-and-process
                  (claude-code-ide--create-terminal-session
                   buffer-name working-dir port continue resume session-id
                   nil (claude-code-ide-start-spec-prompt launch)
                   (lambda ()
                     (let ((command (claude-code-ide-provider-call
                                     provider operation instance launch nil)))
                       (when (claude-code-ide-provider-unavailable-p command)
                         (error "The %s provider cannot %s an instance"
                                (claude-code-ide-provider-name provider) operation))
                       command))))
                 (buffer (car buffer-and-process))
                 (process (cdr buffer-and-process)))
            (setf (claude-code-ide-mcp-session-buffer session) buffer
                  (claude-code-ide-mcp-session-process session) process)
            (setf (claude-code-ide-instance-buffer instance) buffer)
            ;; The ghostel process object is a pipe: the CLI is its
            ;; native child.  Record the PID and its start time now,
            ;; while the child surely runs.
            (when-let* ((pid (claude-code-ide--process-pid process)))
              (setf (claude-code-ide-instance-pid instance) pid
                    (claude-code-ide-instance-process-start-time instance)
                    (claude-code-ide-or-unknown
                     (when-let* ((start (alist-get 'start (process-attributes pid))))
                       (float-time start)))))
            ;; Record the background process groups of the CLI
            (when (fboundp 'claude-code-ide-process-track)
              (condition-case err
                  (claude-code-ide-process-track instance process)
                (error
                 (message "Cannot track the processes of %s: %s"
                          display (error-message-string err)))))
            (claude-code-ide-mcp-server-update-session-buffer session-id buffer)
            (with-current-buffer buffer
              (setq-local claude-code-ide--session session))
            ;; Install global terminal advice for the first live instance
            (claude-code-ide--maybe-install-global-advice)
            ;; Set up process sentinel to clean up when Claude exits.
            ;; The ghostel backend stashes its native sentinel on the
            ;; process so we can chain it here — otherwise ghostel's
            ;; buffer-local timers and focus-change hook never tear down.
            (let ((prev-sentinel (process-get process 'claude-code-ide--ghostel-sentinel)))
              (set-process-sentinel process
                                    (lambda (proc event)
                                      (when prev-sentinel
                                        (ignore-errors (funcall prev-sentinel proc event)))
                                      ;; Check for abnormal exit with error code.
                                      ;; A CLI that exits in a soft stop of Emacs
                                      ;; gets no exit message
                                      (when (and (string-match "exited abnormally with code \\([0-9]+\\)" event)
                                                 (not (process-get proc 'claude-code-ide--stopping)))
                                        (let ((exit-code (string-to-number (match-string 1 event))))
                                          (claude-code-ide-debug "%s process exited with code %d, event: %s"
                                                                 display exit-code event)
                                          (let ((text (claude-code-ide-provider-call
                                                       provider 'exit-message exit-code launch program)))
                                            (when (stringp text)
                                              (message "%s" text)))))
                                      (when (or (string-match "finished" event)
                                                (string-match "exited" event)
                                                (string-match "killed" event)
                                                (string-match "terminated" event))
                                        (claude-code-ide--cleanup-session session)))))
            ;; Also add buffer kill hook as a backup.  The buffer-dying
            ;; flag stops cleanup from nested-killing the buffer while
            ;; the backend's own kill hooks still have to run on it.
            (with-current-buffer buffer
              (add-hook 'kill-buffer-hook
                        (lambda ()
                          (claude-code-ide--cleanup-session session 'buffer-dying))
                        nil t)
              ;; Set up terminal keybindings
              (claude-code-ide--setup-terminal-keybindings)
              ;; The cleanup alone keeps or kills the buffer at the exit
              ;; (`claude-code-ide-keep-stopped-buffers'), as for ghostel:
              ;; the sentinel above replaces the one of vterm and of eat,
              ;; and the exit setting of the backend stays off
              (when (eq claude-code-ide-terminal-backend 'eat)
                (setq-local eat-kill-buffer-on-exit nil)))
            ;; Stabilization period for terminal layout initialization
            (sleep-for claude-code-ide-terminal-initialization-delay)
            ;; The CLI can die within the stabilization delay (e.g. it
            ;; failed to exec in the terminal backend's environment), in
            ;; which case the exit sentinel has already cleaned it up: the
            ;; buffer is gone, or kept with the output of the CLI
            ;; (`claude-code-ide-keep-stopped-buffers').  Displaying it as
            ;; a session would surface only as a cryptic
            ;; wrong-type-argument, so fail with a real explanation.
            (unless (and (buffer-live-p buffer) (process-live-p process))
              ;; The copy of the buffer, so that the message names it: the
              ;; one that the sentinel made, else one made now, which the
              ;; cleanup of the error then keeps
              (let ((kept (and claude-code-ide-keep-stopped-buffers
                               (if (buffer-live-p buffer)
                                   (claude-code-ide--keep-stopped-buffer buffer session)
                                 (claude-code-ide--stopped-buffer-of session)))))
                (error "%s exited immediately after startup.  Verify that its program (%s) is executable in the %s backend's environment%s"
                       display program claude-code-ide-terminal-backend
                       (if kept
                           (format ".  Its output is in the buffer %s" (buffer-name kept))
                         ""))))
            ;; Display the buffer in a side window
            (claude-code-ide--display-buffer-in-side-window buffer)
            (claude-code-ide-log "%s %sstarted in %s%s%s"
                                 display
                                 (cond (fork "forked and ")
                                       (continue "continued and ")
                                       ((or resume resume-id) "resumed and ")
                                       (t ""))
                                 (claude-code-ide--session-display-name session)
                                 (if port (format " with MCP on port %d" port) "")
                                 ;; A note of the provider's launch, such as
                                 ;; the debug mode of Claude Code
                                 (if-let* ((note (claude-code-ide-instance-property
                                                  instance :launch-note)))
                                     (format " (%s)" note)
                                   ""))
            (claude-code-ide--run-session-hook 'claude-code-ide-session-start-functions
                                               session launch)
            ;; Delayed so the startup message above stays readable first
            (run-with-timer 2 nil #'claude-code-ide--maybe-recommend-ghostel)))
      ((error quit)
       ;; Before the cleanup, while the descriptor is still registered:
       ;; the functions resolve what the prepare hook recorded
       (when prepared
         (claude-code-ide--run-session-hook 'claude-code-ide-session-start-failed-functions
                                            session launch err))
       ;; Session creation failed (or was quit) - tear down only THIS
       ;; instance; a directory-wide stop would kill sibling instances'
       ;; servers.  Once a terminal buffer exists, the full per-session
       ;; cleanup also kills it and its process — leaving it around would
       ;; orphan a running CLI nothing tracks anymore.
       (unless (and session (claude-code-ide-mcp-session-cleanup-done session))
         (if (and session (claude-code-ide-mcp-session-buffer session))
             ;; A start that failed or was quit leaves no new copy; the
             ;; copy of a CLI that exited at once is made above already
             (let ((claude-code-ide-keep-stopped-buffers nil))
               (claude-code-ide--cleanup-session session))
           (when registered
             (claude-code-ide-mcp-server-session-ended session-id))
           (when session
             (claude-code-ide-mcp--stop-session session))))
       ;; The launch may have written the MCP config file before the
       ;; terminal failed; the cleanup above runs only with a buffer
       (claude-code-ide--delete-mcp-config-file session-id)
       (when instance
         (claude-code-ide-instance-unregister (claude-code-ide-instance-id instance)))
       ;; Re-signal the error with improved message
       (signal (car err) (cdr err))))))

;;; Provider choice
;;
;; The commands below start an instance of the current provider.  The
;; current provider is the one that you used last: the menu toggles it,
;; and a prefix argument asks for it.  It is kept in a small file, so
;; that it persists across Emacs restarts.  A restore or a reopen of a
;; saved session uses the provider of that session, never this one.

(defcustom claude-code-ide-provider-file nil
  "File that keeps the current provider across Emacs restarts.
nil means the file current-provider in the report directory of the
session registry.  A missing or unreadable file, or a provider that
is not registered, gives `claude-code-ide-default-provider'."
  :type '(choice (const :tag "In the report directory" nil)
                 file)
  :group 'claude-code-ide)

(defvar claude-code-ide--current-provider nil
  "Name of the current provider, or nil for the default provider.")

(defvar claude-code-ide--current-provider-read nil
  "Non-nil once the provider file was read in this Emacs.")

(defun claude-code-ide--provider-file ()
  "Return the file that keeps the current provider."
  (expand-file-name
   (or claude-code-ide-provider-file
       (expand-file-name "current-provider"
                         (if (fboundp 'claude-code-ide-mcp-server--report-directory)
                             (claude-code-ide-mcp-server--report-directory)
                           "~/.emacs-claude-code-ide-state-reports/")))))

(defun claude-code-ide--read-provider-file ()
  "Return the provider name in the provider file, or nil.
The file holds the name alone.  A missing file, an unreadable file
and a name that no provider has ever had give nil."
  (ignore-errors
    (let ((file (claude-code-ide--provider-file)))
      (when (file-readable-p file)
        (let ((text (string-trim
                     (with-temp-buffer
                       (insert-file-contents file nil 0 200)
                       (buffer-string)))))
          (when (string-match-p "\\`[a-z][a-z0-9-]*\\'" text)
            (intern-soft text)))))))

(defun claude-code-ide--write-provider-file (name)
  "Write the provider NAME to the provider file atomically.
A failure gives a message and does not signal an error."
  (condition-case err
      (let* ((file (claude-code-ide--provider-file))
             (dir (file-name-directory file)))
        (unless (file-directory-p dir)
          (with-file-modes #o700
            (make-directory dir t)))
        (let ((temp (let ((coding-system-for-write 'utf-8-unix))
                      (make-temp-file (expand-file-name ".current-provider-" dir)
                                      nil ".tmp" (format "%s\n" name)))))
          (condition-case err
              (rename-file temp file t)
            (error
             (ignore-errors (delete-file temp))
             (signal (car err) (cdr err))))))
    (error
     (message "Cannot save the current provider: %s" (error-message-string err)))))

(defun claude-code-ide-current-provider ()
  "Return the name of the current provider.
It is the provider that you used last, from the provider file, when
that provider is registered.  Otherwise it is
`claude-code-ide-default-provider'."
  (unless claude-code-ide--current-provider-read
    (setq claude-code-ide--current-provider (claude-code-ide--read-provider-file)
          claude-code-ide--current-provider-read t))
  (if (and claude-code-ide--current-provider
           (claude-code-ide-get-provider claude-code-ide--current-provider))
      claude-code-ide--current-provider
    claude-code-ide-default-provider))

(defun claude-code-ide-set-current-provider (name)
  "Make the provider NAME the current provider, save it, and return NAME.
Signal a `user-error' when no provider NAME is registered."
  (unless (claude-code-ide-get-provider name)
    (user-error "No coding-agent provider named `%s' is registered" name))
  (setq claude-code-ide--current-provider name
        claude-code-ide--current-provider-read t)
  (claude-code-ide--write-provider-file name)
  name)

(defun claude-code-ide--provider-display-name (name)
  "Return the display name of the provider NAME, or NAME as a string."
  (if-let* ((provider (claude-code-ide-get-provider name)))
      (claude-code-ide-provider-display-name provider)
    (format "%s" name)))

(defun claude-code-ide--next-provider (name)
  "Return the registered provider after NAME, in registration order.
After the last one comes the first one again."
  (let* ((names (claude-code-ide-provider-names))
         (rest (cdr (memq name names))))
    (or (car rest) (car names))))

;;;###autoload
(defun claude-code-ide-toggle-provider ()
  "Make the next registered provider the current provider.
The start commands and the menu use the current provider, and it
persists across Emacs restarts."
  (interactive)
  (let ((name (claude-code-ide-set-current-provider
               (claude-code-ide--next-provider (claude-code-ide-current-provider)))))
    (message "Provider for new instances: %s"
             (claude-code-ide--provider-display-name name))
    name))

(defun claude-code-ide--read-provider ()
  "Ask for a provider with completion; the current one is the default.
Return its name."
  (let* ((current (claude-code-ide-current-provider))
         (names (mapcar #'symbol-name (claude-code-ide-provider-names)))
         (choice (completing-read (format "Provider (default %s): " current)
                                  names nil t nil nil (symbol-name current))))
    (intern (if (string-empty-p choice) (symbol-name current) choice))))

(defun claude-code-ide--start-current-provider (&optional continue resume interactive)
  "Start an instance of the current provider; CONTINUE and RESUME as usual.
INTERACTIVE goes to the `interactive' slot of the start spec.
With a prefix argument, ask for the provider first, and make it the
current one.  The start then asks for the instance name, as it does
with a prefix argument.  A RESUME of a provider with a resume command
calls that command instead."
  (let* ((name (if current-prefix-arg
                   (claude-code-ide-set-current-provider (claude-code-ide--read-provider))
                 (claude-code-ide-current-provider)))
         (command (and resume (not continue)
                       (claude-code-ide-provider-resume-command
                        (claude-code-ide-resolve-provider name)))))
    (if command
        (funcall command)
      (let ((claude-code-ide-default-provider name))
        (claude-code-ide--start-session continue resume nil interactive)))))

;;;###autoload
(defun claude-code-ide ()
  "Start a new instance of the current provider for the current project.
The current provider is the one that you used last; the menu
`claude-code-ide-menu' shows and toggles it.  With a prefix argument,
ask for the provider first.
Always creates a new instance; a project may run several concurrently.
When the project already has instances (or with a prefix argument),
prompts for an optional instance name.  Use `claude-code-ide-toggle',
`claude-code-ide-switch-to-buffer' or `claude-code-ide-list-sessions'
to reach running instances."
  (interactive)
  (claude-code-ide--start-current-provider nil nil (called-interactively-p 'any)))

;;;###autoload
(defun claude-code-ide-resume ()
  "Resume a conversation in a new instance of the current provider.
This starts the CLI with its conversation picker (Claude Code: -r), or
calls the resume command of the provider (Codex: a list in Emacs).
With a prefix argument, ask for the provider first.  Always creates a
new instance."
  (interactive)
  (claude-code-ide--start-current-provider nil t (called-interactively-p 'any)))

;;;###autoload
(defun claude-code-ide-continue ()
  "Continue the most recent conversation in a new instance.
The instance uses the current provider (Claude Code: -c, in the
current directory).  With a prefix argument, ask for the provider
first.  Always creates a new instance; a second continued instance
forks the same conversation."
  (interactive)
  (claude-code-ide--start-current-provider t nil (called-interactively-p 'any)))

;;;###autoload
(defun claude-code-ide-check-status ()
  "Check the CLI status of the current provider."
  (interactive)
  (let* ((provider (claude-code-ide-resolve-provider (claude-code-ide-current-provider)))
         (display (claude-code-ide-provider-display-name provider))
         (detected (claude-code-ide-provider-call provider 'detect t)))
    (if (plist-get detected :available)
        (claude-code-ide-log "%s CLI version: %s" display
                             (claude-code-ide-format-value (plist-get detected :version)))
      (claude-code-ide-log "%s is not installed." display))))

;;;###autoload
(defun claude-code-ide-stop ()
  "Stop a Claude Code instance of the current project or directory.
Stopping is destructive, so the target is never guessed: the current
terminal buffer, the sole instance, or the sole visible one is
unambiguous; otherwise (and with a prefix argument) a completing-read
picks the instance."
  (interactive)
  (let ((session (claude-code-ide--resolve-session 'prompt "Stop Claude instance: ")))
    (if (not session)
        (claude-code-ide-log "No Claude Code session is running in this directory")
      (let ((display-name (claude-code-ide--session-display-name session)))
        (claude-code-ide-log "Stopping Claude Code %s..." display-name)
        ;; The buffer kill ends the CLI from timers
        (claude-code-ide--stop-session session)))))

;;;###autoload
(defun claude-code-ide-stop-all (&optional all-projects)
  "Stop every Claude Code instance in the current project.
With prefix argument ALL-PROJECTS, stop the instances of all projects."
  (interactive "P")
  (let ((sessions (if all-projects
                      (claude-code-ide-mcp--active-sessions)
                    (claude-code-ide-mcp--sessions-for-project
                     (claude-code-ide--get-working-directory)))))
    (if (null sessions)
        (claude-code-ide-log "No Claude Code sessions to stop")
      (when (y-or-n-p (if all-projects
                          (format "Stop all %d Claude Code instance%s? "
                                  (length sessions)
                                  (if (cdr sessions) "s" ""))
                        (format "Stop %d Claude Code instance%s in %s? "
                                (length sessions)
                                (if (cdr sessions) "s" "")
                                (file-name-nondirectory
                                 (directory-file-name
                                  (claude-code-ide--get-working-directory))))))
        ;; One instance's teardown error must not strand the rest
        (dolist (session sessions)
          (condition-case err
              (claude-code-ide--stop-session session)
            (error
             (claude-code-ide-log "Error stopping %s: %s"
                                  (claude-code-ide--session-display-name session)
                                  (error-message-string err)))))
        (claude-code-ide-log "Stopped %d Claude Code instance%s"
                             (length sessions)
                             (if (cdr sessions) "s" ""))))))

;;;###autoload
(defun claude-code-ide-rename-session ()
  "Rename a Claude Code instance of the current project.
The name shows up in the buffer name, session lists and prompts.
Empty input converts the instance to the lowest free auto number."
  (interactive)
  (let ((session (claude-code-ide--resolve-session 'prompt "Rename Claude instance: ")))
    (unless session
      (user-error "No Claude Code session for this project"))
    (let* ((project-dir (claude-code-ide-mcp-session-project-dir session))
           (old-name (claude-code-ide--session-display-name session))
           (new-name (claude-code-ide--read-instance-name
                      project-dir
                      (format "Rename %s to (empty for auto number): " old-name)
                      session)))
      (setf (claude-code-ide-mcp-session-instance-name session) new-name)
      (when-let* ((instance (claude-code-ide-instance-of-session session)))
        (setf (claude-code-ide-instance-display-name instance)
              (claude-code-ide--session-display-name session)))
      (when-let* ((buffer (claude-code-ide-mcp-session-buffer session)))
        (when (buffer-live-p buffer)
          (with-current-buffer buffer
            (rename-buffer (let ((claude-code-ide--naming-provider
                                  (when-let* ((instance (claude-code-ide-instance-of-session session)))
                                    (claude-code-ide-get-provider
                                     (claude-code-ide-instance-provider instance)))))
                             (claude-code-ide--instance-buffer-name project-dir new-name))
                           t))))
      (claude-code-ide--run-session-hook 'claude-code-ide-session-rename-functions session)
      (claude-code-ide-log "Renamed Claude session %s to %s"
                           old-name
                           (claude-code-ide--session-display-name session)))))

;;;###autoload
(defun claude-code-ide-switch-to-buffer ()
  "Switch to a Claude Code buffer of the current project.
With several instances the most recently used one is chosen (a prefix
argument picks explicitly).  The window is always focused: explicit
navigation overrides `claude-code-ide-focus-on-open'."
  (interactive)
  (let ((session (claude-code-ide--resolve-session 'auto "Switch to Claude instance: ")))
    (unless session
      (user-error "No Claude Code session for this project.  Use M-x claude-code-ide to start one"))
    (let ((buffer (claude-code-ide-mcp-session-buffer session)))
      (if-let* ((window (and buffer (get-buffer-window buffer))))
          ;; Buffer is visible, just focus it
          (select-window window)
        ;; Buffer exists but not visible, display it and focus it
        (when-let* ((window (claude-code-ide--display-buffer-in-side-window buffer)))
          (select-window window))))))

;;;###autoload
(defun claude-code-ide-list-sessions ()
  "List all active Claude Code instances and switch to the selected one."
  (interactive)
  (claude-code-ide--cleanup-dead-sessions)
  (let* ((sessions (sort (claude-code-ide-mcp--active-sessions)
                         (lambda (a b)
                           (> (or (claude-code-ide-mcp-session-last-used a) 0)
                              (or (claude-code-ide-mcp-session-last-used b) 0)))))
         (candidates
          (mapcar (lambda (session)
                    (cons (format "%s — %s (%s)"
                                  (claude-code-ide--session-display-name session)
                                  (abbreviate-file-name
                                   (claude-code-ide-mcp-session-project-dir session))
                                  (if (claude-code-ide-mcp-session-client session)
                                      "connected" "waiting"))
                          session))
                  sessions)))
    (if candidates
        (let* ((choice (completing-read "Switch to Claude Code session: "
                                        candidates nil t))
               (session (cdr (assoc choice candidates))))
          (when session
            (let ((buffer (claude-code-ide-mcp-session-buffer session)))
              (if (and buffer (buffer-live-p buffer))
                  (when-let* ((window (claude-code-ide--display-buffer-in-side-window buffer)))
                    (select-window window))
                (user-error "Buffer for session %s no longer exists" choice)))))
      (claude-code-ide-log "No active Claude Code sessions"))))

;;;###autoload
(defun claude-code-ide-insert-at-mentioned ()
  "Insert selected text into a Claude prompt.
Targets one instance: the current terminal, the sole or sole-visible
instance, else the most recently used one (prefix argument picks)."
  (interactive)
  (let ((session (claude-code-ide--resolve-session 'auto "Send selection to Claude instance: ")))
    (if (and session (claude-code-ide-mcp-session-client session))
        (progn
          (claude-code-ide-mcp-send-at-mentioned session)
          (claude-code-ide-debug "Sent selection to Claude Code"))
      (user-error "Claude Code is not connected.  Please start Claude Code first"))))

;;;###autoload
(defun claude-code-ide-clear-selection ()
  "Drop the file or selection Claude shows in its prompt.
The prompt's \"In <file>\" or \"N lines selected\" label disappears and
the next prompt carries no opened-file or selection reminder.  The file
stays dismissed while the cursor moves inside it; selecting a region or
visiting another file shares editor context again.
Targets one instance: the current terminal, the sole or sole-visible
instance, else the most recently used one (prefix argument picks)."
  (interactive)
  (let ((session (claude-code-ide--resolve-session
                  'auto "Clear editor context of Claude instance: ")))
    (if (and session (claude-code-ide-mcp-session-client session))
        (progn
          (claude-code-ide-mcp-clear-selection session)
          (claude-code-ide-debug "Cleared editor context"))
      (user-error "Claude Code is not connected.  Please start Claude Code first"))))

;;;###autoload
(defun claude-code-ide-send-escape ()
  "Send escape key to a Claude Code terminal of the current project.
Inside a Claude terminal buffer it always targets that instance."
  (interactive)
  (let ((session (claude-code-ide--resolve-session 'auto "Send ESC to Claude instance: ")))
    (if-let* ((buffer (and session (claude-code-ide-mcp-session-buffer session))))
        (with-current-buffer buffer
          (claude-code-ide--terminal-send-escape))
      (user-error "No Claude Code session for this project"))))

;;;###autoload
(defun claude-code-ide-insert-newline ()
  "Send newline (backslash + return) to a Claude Code terminal.
This simulates typing backslash followed by Enter, which Claude Code
interprets as a newline.  Inside a Claude terminal buffer it always
targets that instance."
  (interactive)
  (let ((session (claude-code-ide--resolve-session 'auto "Send newline to Claude instance: ")))
    (if-let* ((buffer (and session (claude-code-ide-mcp-session-buffer session))))
        (with-current-buffer buffer
          (claude-code-ide--terminal-send-string "\\")
          ;; Small delay to ensure prompt text is processed before sending return
          (sit-for 0.1)
          (claude-code-ide--terminal-send-return))
      (user-error "No Claude Code session for this project"))))

;;;###autoload
(defun claude-code-ide-toggle-vterm-optimization ()
  "Toggle vterm rendering optimization.
This command switches the advanced rendering optimization on or off.
Use this to balance between visual smoothness and raw responsiveness."
  (interactive)
  (setq claude-code-ide-vterm-anti-flicker
        (not claude-code-ide-vterm-anti-flicker))
  (message "Vterm rendering optimization %s"
           (if claude-code-ide-vterm-anti-flicker
               "enabled (smoother display with minimal latency)"
             "disabled (direct rendering, maximum responsiveness)")))

;;;###autoload
(defun claude-code-ide-send-prompt (&optional prompt session)
  "Send a prompt to a Claude Code terminal.
When called interactively, reads a prompt from the minibuffer.
When called programmatically, sends the given PROMPT string; SESSION
overrides the automatic instance resolution.  Return the result of the
provider's submit-prompt operation.  When the provider cannot submit a
prompt, that result is (:status unavailable ...); interactively, this
signals a `user-error' instead."
  (interactive)
  (let ((session (or session
                     (claude-code-ide--resolve-session 'auto "Send prompt to Claude instance: "))))
    (if-let* ((buffer (and session (claude-code-ide-mcp-session-buffer session))))
        (let ((prompt-to-send (or prompt (read-string "Claude prompt: "))))
          (when (not (string-empty-p prompt-to-send))
            ;; The instance's provider types the prompt
            (let* ((instance (claude-code-ide-instance-of-session session))
                   (result (if instance
                               (claude-code-ide-provider-call
                                (claude-code-ide-instance-provider instance)
                                'submit-prompt instance prompt-to-send)
                             (claude-code-ide--terminal-submit buffer prompt-to-send))))
              (cond
               ((not (claude-code-ide-provider-unavailable-p result))
                (claude-code-ide-debug "Sent prompt to Claude Code: %s" prompt-to-send))
               ((called-interactively-p 'any)
                (user-error "The %s provider cannot submit a prompt"
                            (claude-code-ide-instance-provider instance))))
              result)))
      (user-error "No Claude Code session for this project"))))

(defun claude-code-ide--current-tab-key ()
  "Return a key identifying the current tab-bar tab, or \"none\".
Tab-bar tabs keep independent window layouts, so everything that
remembers window sets must be scoped per tab."
  (or (and (fboundp 'tab-bar--current-tab)
           (alist-get 'name (tab-bar--current-tab)))
      "none"))

(defun claude-code-ide--hidden-panel-get (scope)
  "Return the remembered hidden window set for SCOPE in this frame's tab.
SCOPE is a project directory for the project panel, or `:all' for the
whole-tab panel of `claude-code-ide-toggle-recent'."
  (cdr (assoc (cons (claude-code-ide--current-tab-key) scope)
              (frame-parameter nil 'claude-code-ide-hidden-panel))))

(defun claude-code-ide--hidden-panel-set (scope sessions)
  "Remember SESSIONS as SCOPE's hidden window set in this frame's tab.
A nil SESSIONS drops the entry, so consumed or stale sets don't keep
dead session structs alive in the frame parameter.  Entries belonging
to tabs that no longer exist are pruned on the way."
  (let* ((key (cons (claude-code-ide--current-tab-key) scope))
         (live-tabs (and (fboundp 'tab-bar-tabs)
                         (mapcar (lambda (tab) (alist-get 'name (cdr tab)))
                                 (tab-bar-tabs))))
         (rest (cl-remove-if (lambda (entry)
                               (or (equal (car entry) key)
                                   (and live-tabs
                                        (not (member (caar entry) live-tabs)))))
                             (frame-parameter nil 'claude-code-ide-hidden-panel))))
    (set-frame-parameter nil 'claude-code-ide-hidden-panel
                         (if sessions
                             (cons (cons key sessions) rest)
                           rest))))

;;;###autoload
(defun claude-code-ide-toggle (&optional pick)
  "Toggle the current project's Claude Code windows as a panel.
When any of the project's instances, or a buffer that a stopped
instance of it left, is visible, hide them all and remember the set of
instances; otherwise restore the remembered set, falling back to the
most recently used instance.  With prefix argument PICK,
choose a single instance and toggle only its window.
Tab-bar tabs keep independent window layouts, so hiding and restoring
apply to the current tab only."
  (interactive "P")
  (let* ((project-dir (claude-code-ide--get-working-directory))
         (sessions (claude-code-ide-mcp--sessions-for-project project-dir))
         (stopped (claude-code-ide--stopped-windows project-dir)))
    (unless (or sessions (and stopped (not pick)))
      (user-error "No Claude Code session for this project"))
    (if pick
        (when-let* ((session (claude-code-ide--read-project-session
                              "Toggle Claude instance: " project-dir)))
          (claude-code-ide--toggle-existing-window session))
      (let ((visible (claude-code-ide--visible-project-sessions project-dir)))
        (if (or visible stopped)
            (progn
              (claude-code-ide--hidden-panel-set project-dir visible)
              (dolist (session visible)
                (claude-code-ide--toggle-existing-window session))
              ;; The windows of stopped buffers close too; a restore
              ;; brings back only instances
              (dolist (window stopped)
                (ignore-errors (delete-window window)))
              ;; Stay silent for a single window, matching the
              ;; single-instance behavior before panels existed
              (when (cdr visible)
                (message "Hid %d Claude Code windows" (length visible))))
          ;; Restore the remembered set (skipping stopped instances),
          ;; else show the most recently used instance
          (let ((restore (or (cl-remove-if-not (lambda (s) (memq s sessions))
                                               (claude-code-ide--hidden-panel-get project-dir))
                             (list (claude-code-ide-mcp--mru-session project-dir)))))
            (claude-code-ide--hidden-panel-set project-dir nil)
            (dolist (session restore)
              (claude-code-ide--toggle-existing-window session))))))))

;;;###autoload
(defun claude-code-ide-show-all (&optional all-projects)
  "Show every Claude Code instance of the current project.
Each hidden instance's window opens in its own side-window slot;
already visible ones are left in place.  Unlike `claude-code-ide-toggle',
this ignores the remembered panel set, so it also recovers instances
whose windows were deleted manually.  With prefix argument
ALL-PROJECTS, show the instances of all projects."
  (interactive "P")
  (let ((sessions (if all-projects
                      (claude-code-ide-mcp--active-sessions)
                    (claude-code-ide-mcp--sessions-for-project
                     (claude-code-ide--get-working-directory))))
        (shown 0))
    (unless sessions
      (user-error "No Claude Code session%s"
                  (if all-projects "s" " for this project")))
    (dolist (session sessions)
      (let ((buffer (claude-code-ide-mcp-session-buffer session)))
        (when (and buffer
                   (buffer-live-p buffer)
                   (not (claude-code-ide--session-visible-p session)))
          (claude-code-ide--display-buffer-in-side-window buffer)
          (cl-incf shown))))
    (message (if (zerop shown)
                 "All Claude Code instances already visible"
               (format "Showing %d Claude Code instance%s"
                       shown (if (> shown 1) "s" ""))))))

;;;###autoload
(defun claude-code-ide-attach-to-tab ()
  "Attach the Claude Code instance of the current buffer to the current tab.
The instance's diffs open in the tab it is attached to (see
`claude-code-ide-switch-tab-on-ediff').  Without `tab-bar-mode' the
instance is attached to no tab.  Signals a `user-error' outside a
Claude Code buffer."
  (interactive)
  (let ((session (or (claude-code-ide--buffer-session)
                     (user-error "Not in a Claude Code buffer"))))
    (setf (claude-code-ide-mcp-session-original-tab session)
          (when (fboundp 'tab-bar--current-tab)
            (tab-bar--current-tab)))
    (message "Attached %s to the current tab"
             (claude-code-ide--session-display-name session))))

(define-obsolete-function-alias 'claude-code-ide-toggle-window
  #'claude-code-ide-toggle "0.3.0")

;;;###autoload
(defun claude-code-ide-toggle-recent ()
  "Toggle visibility of all Claude Code windows in the current tab.
If any Claude window is visible, also one of a buffer that a stopped
instance left, hide all of them and remember the set of instances.
If none is visible, restore the remembered set, falling back to
the most recently accessed instance.  Tab-bar tabs keep independent
window layouts, so each tab hides and restores its own set."
  (interactive)
  (let ((visible (cl-remove-if-not #'claude-code-ide--session-visible-p
                                   (claude-code-ide-mcp--active-sessions)))
        (stopped (claude-code-ide--stopped-windows)))
    (cond
     ;; Close all visible windows, remembering the set; the windows of
     ;; stopped buffers close too, and a restore brings back instances
     ((or visible stopped)
      (claude-code-ide--hidden-panel-set :all visible)
      (dolist (session visible)
        (claude-code-ide--toggle-existing-window session))
      (dolist (window stopped)
        (ignore-errors (delete-window window)))
      (message "Closed all Claude Code windows%s"
               (if (and (fboundp 'tab-bar-tabs)
                        (cdr (tab-bar-tabs)))
                   " in this tab" "")))

     ;; Restore the remembered set (skipping stopped instances)
     ((cl-remove-if #'claude-code-ide-mcp-session-cleanup-done
                    (claude-code-ide--hidden-panel-get :all))
      (let ((restore (cl-remove-if #'claude-code-ide-mcp-session-cleanup-done
                                   (claude-code-ide--hidden-panel-get :all))))
        (claude-code-ide--hidden-panel-set :all nil)
        (dolist (session restore)
          (claude-code-ide--display-buffer-in-side-window
           (claude-code-ide-mcp-session-buffer session)))
        (message "Restored %d Claude Code window%s"
                 (length restore) (if (cdr restore) "s" ""))))

     ;; No remembered set, show the most recent one
     ((and claude-code-ide--last-accessed-buffer
           (buffer-live-p claude-code-ide--last-accessed-buffer))
      (claude-code-ide--display-buffer-in-side-window claude-code-ide--last-accessed-buffer)
      (message "Opened most recent Claude Code session"))

     ;; No recent session available
     (t
      (user-error "No recent Claude Code session to toggle")))))

;; The session registry lives in its own file.  These autoloads make its
;; commands available also when the package is loaded from a source
;; directory, where no autoload file is generated.
(autoload 'claude-code-ide-session-registry-mode "claude-code-ide-session-registry" nil t)
(autoload 'claude-code-ide-restore-sessions "claude-code-ide-session-registry" nil t)
(autoload 'claude-code-ide-reopen-session "claude-code-ide-session-registry" nil t)
(autoload 'claude-code-ide-archive-session "claude-code-ide-session-registry" nil t)
(autoload 'claude-code-ide-forget-session "claude-code-ide-session-registry" nil t)
(autoload 'claude-code-ide-list-session-registry "claude-code-ide-session-registry" nil t)
(autoload 'claude-code-ide-session-status-mode "claude-code-ide-session-status" nil t)
(autoload 'claude-code-ide-show-session-status "claude-code-ide-session-status" nil t)
(autoload 'claude-code-ide-visit-waiting-session "claude-code-ide-session-status" nil t)
(provide 'claude-code-ide)

;; Load points.  Each optional file below adds a part of the package
;; without an edit to this file.  A missing file is skipped, and an
;; error in a file gives a warning.  The files load after the `provide'
;; above, because each of them requires this file.
(defun claude-code-ide--require-optional (feature)
  "Load the optional FEATURE when its file exists, and return non-nil if it loaded.
An error inside the file gives a warning, so that the core package
still loads."
  (condition-case err
      (require feature nil t)
    (error
     (display-warning 'claude-code-ide
                      (format "Cannot load the optional file %s: %s"
                              feature (error-message-string err)))
     nil)))

(claude-code-ide--require-optional 'claude-code-ide-process)
(claude-code-ide--require-optional 'claude-code-ide-codex)
(claude-code-ide--require-optional 'claude-code-ide-control)
(claude-code-ide--require-optional 'claude-code-ide-transcript)
(claude-code-ide--require-optional 'claude-code-ide-handover)
(claude-code-ide--require-optional 'claude-code-ide-review)
(claude-code-ide--require-optional 'claude-code-ide-mailbox)
(claude-code-ide--require-optional 'claude-code-ide-menu-bar)

;; The Codex status adapter gives Codex instances their status hooks
;; and states.  It needs the status file, which loads on demand (for
;; example with `claude-code-ide-session-status-mode'), and status
;; tracking exists only with that file.  So the adapter loads with it.
(with-eval-after-load 'claude-code-ide-session-status
  (claude-code-ide--require-optional 'claude-code-ide-codex-events))

;;; claude-code-ide.el ends here
