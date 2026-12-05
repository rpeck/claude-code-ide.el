;;; claude-code-ide-mcp-http-server-tests.el --- Tests of the MCP HTTP transport  -*- lexical-binding: t; -*-

;;; Commentary:

;; Tests of `claude-code-ide-mcp-http-server--write-reply'.  A client
;; that closes its connection before the reply is a normal event: the
;; reply is dropped and no error leaves the process filter.  An error on
;; a connection that is still open signals as before.  The connections
;; are real pipe processes, so no primitive is stubbed.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'claude-code-ide-mcp-http-server)

(defmacro claude-code-ide-mcp-http-server-tests--with-pipe (var &rest body)
  "Run BODY with VAR bound to a new live pipe process, and delete it after."
  (declare (indent 1))
  `(let ((,var (make-pipe-process :name "cci-test-connection" :noquery t)))
     (unwind-protect (progn ,@body)
       (when (process-live-p ,var) (delete-process ,var)))))

(ert-deftest claude-code-ide-mcp-http-server-tests-write-reply-sent ()
  "A reply on a live connection is written, and the value is t."
  (claude-code-ide-mcp-http-server-tests--with-pipe process
    (let ((written nil))
      (should (eq t (claude-code-ide-mcp-http-server--write-reply
                     process (lambda () (setq written t)))))
      (should written))))

(ert-deftest claude-code-ide-mcp-http-server-tests-write-reply-closed-before ()
  "A connection that is closed before the reply gets no write."
  (claude-code-ide-mcp-http-server-tests--with-pipe process
    (delete-process process)
    (let ((written nil))
      (should-not (claude-code-ide-mcp-http-server--write-reply
                   process (lambda () (setq written t))))
      (should-not written))))

(ert-deftest claude-code-ide-mcp-http-server-tests-write-reply-closed-during ()
  "A write that finds the connection closed signals no error.
Emacs closes the process when a write finds the connection closed,
and then signals; the helper sees a dead process after the error."
  (claude-code-ide-mcp-http-server-tests--with-pipe process
    (should-not (claude-code-ide-mcp-http-server--write-reply
                 process
                 (lambda ()
                   (delete-process process)
                   (error "Process fake no longer connected to pipe; closed it"))))))

(ert-deftest claude-code-ide-mcp-http-server-tests-write-reply-other-error ()
  "An error on a connection that is still open is not hidden."
  (claude-code-ide-mcp-http-server-tests--with-pipe process
    (should-error (claude-code-ide-mcp-http-server--write-reply
                   process (lambda () (error "Some other failure"))))))

(ert-deftest claude-code-ide-mcp-http-server-tests-write-reply-not-a-process ()
  "A connection that is no process counts as open, and gets the write.
The routing tests reply on such stand-in connections."
  (let ((written nil))
    (should (eq t (claude-code-ide-mcp-http-server--write-reply
                   'cci-test-connection (lambda () (setq written t)))))
    (should written)))

(provide 'claude-code-ide-mcp-http-server-tests)
;;; claude-code-ide-mcp-http-server-tests.el ends here
