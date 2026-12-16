;;; ocaml-notes.el --- Navigate GHC-style Notes in the OCaml sources -*- lexical-binding: t -*-

;; Usage:
;;   (add-to-list 'load-path "/path/to/ocaml-gc-docs/tools/emacs")
;;   (require 'ocaml-notes)
;;   (global-set-key (kbd "C-c n g") #'ocaml-notes-goto)
;;   (global-set-key (kbd "C-c n r") #'ocaml-notes-references)
;;
;; With point anywhere on "Note [Some title]" (even when the title is
;; split across a comment line break), `ocaml-notes-goto' jumps to the
;; Note's definition and `ocaml-notes-references' lists everything that
;; refers to it.  Both shell out to the `ocaml-notes' tool, so they see
;; exactly what the linter sees.  M-, returns from a jump.

;;; Code:

(require 'xref)
(require 'grep)

(defgroup ocaml-notes nil
  "GHC-style Notes in the OCaml sources."
  :group 'tools)

(defcustom ocaml-notes-program "ocaml-notes"
  "The ocaml-notes executable."
  :type 'string)

(defun ocaml-notes--root ()
  (or (locate-dominating-file default-directory ".git")
      (user-error "Not inside a git checkout")))

(defun ocaml-notes--normalise (s)
  "Strip comment leaders after line breaks in S and collapse whitespace."
  (let ((s (replace-regexp-in-string
            "\n[ \t]*\\(?:(\\*\\|/\\*\\|\\*\\|//\\|#\\|--\\)?" " " s)))
    (string-trim (replace-regexp-in-string "[ \t]+" " " s))))

(defun ocaml-notes--name-at-point ()
  "Return the title of the Note mentioned at point, or nil."
  (save-excursion
    (let ((pt (point)) found)
      (forward-line -1)
      (while (and (not found) (re-search-forward "Note \\[" (line-end-position 3) t))
        (let ((start (point)))
          (when (re-search-forward "\\]" (line-end-position 2) t)
            (when (and (<= (- start 6) pt) (<= pt (point)))
              (setq found (ocaml-notes--normalise
                           (buffer-substring-no-properties start (1- (point)))))))))
      found)))

(defun ocaml-notes--run (mode)
  (let ((default-directory (ocaml-notes--root)))
    (with-temp-buffer
      (unless (zerop (call-process ocaml-notes-program nil t nil mode))
        (user-error "%s %s failed" ocaml-notes-program mode))
      (let (entries)
        (goto-char (point-min))
        (while (re-search-forward
                "^\\(def\\|ref\\) +\\([^:]+\\):\\([0-9]+\\):\\([0-9]+\\): +Note \\[\\(.*\\)\\]$" nil t)
          (push (list (match-string 5) (match-string 2)
                      (string-to-number (match-string 3))
                      (string-to-number (match-string 4)))
                entries))
        (nreverse entries)))))

(defun ocaml-notes--read-name (prompt)
  (let ((at (ocaml-notes--name-at-point)))
    (if (and at (not current-prefix-arg))
        at
      (completing-read prompt (delete-dups (mapcar #'car (ocaml-notes--run "defs")))
                       nil nil nil nil at))))

;;;###autoload
(defun ocaml-notes-goto (name)
  "Jump to the definition of Note [NAME]."
  (interactive (list (ocaml-notes--read-name "Note: ")))
  (let* ((root (ocaml-notes--root))
         (def (assoc name (ocaml-notes--run "defs"))))
    (unless def (user-error "No definition of Note [%s]" name))
    (xref-push-marker-stack)
    (find-file (expand-file-name (nth 1 def) root))
    (goto-char (point-min))
    (forward-line (1- (nth 2 def)))
    (move-to-column (nth 3 def))))

;;;###autoload
(defun ocaml-notes-references (name)
  "List every reference to Note [NAME] in a grep-mode buffer."
  (interactive (list (ocaml-notes--read-name "References to Note: ")))
  (let* ((root (ocaml-notes--root))
         (refs (seq-filter (lambda (e) (equal (car e) name))
                           (ocaml-notes--run "refs"))))
    (with-current-buffer (get-buffer-create "*ocaml-notes*")
      (let ((inhibit-read-only t))
        (erase-buffer)
        (setq default-directory root)
        (insert (format "References to Note [%s]:\n\n" name))
        (dolist (r refs)
          (insert (format "%s:%d:%d: Note [%s]\n" (nth 1 r) (nth 2 r) (1+ (nth 3 r)) name))))
      (grep-mode)
      (pop-to-buffer (current-buffer)))))

(provide 'ocaml-notes)
;;; ocaml-notes.el ends here
