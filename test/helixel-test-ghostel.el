;;; helixel-test-ghostel.el --- Tests for helixel-ghostel  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  jixiuf

;; Author: jixiuf <https://github.com/jixiuf>
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Keywords: tests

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

;; Tests for helixel-ghostel.el — pure-logic coverage without a real
;; PTY: guard predicates, input-region boundaries (prompt start, typed
;; end, autosuggestion exclusion, padding strip), clamping, ESC routing
;; state machine, and keymap remap entries.
;;
;; PTY keystroke sequences, cursor synchronization and redraw advice
;; need a live terminal and are verified manually (see AGENTS.md).

;;; Code:

(require 'ert)
(require 'helixel-ghostel)

(defun helixel-test-ghostel--with-prompt (body-fn)
  "Run BODY-FN in a simulated ghostel prompt buffer.
Binds ghostel state vars so `helixel-ghostel--prompt-active-p' is t:
semi-char input mode, a live cursor at the end of \"$ typed\", and a
prompt region.  No real PTY is involved; the process guard is skipped
by stubbing `helixel-ghostel--terminal-live-p' — the buffer-level
logic under test (boundaries, clamps) does not depend on it."
  (with-temp-buffer
    (let ((helixel-ghostel-mode t)
          (ghostel--input-mode 'semi-char)
          (ghostel--term (gensym "fake-term"))
          (ghostel--process nil)
          (ghostel--term-rows 5)
          (ghostel--cursor-pos '(7 . 0))
          (ghostel--cursor-char-pos nil)
          (inhibit-read-only t))
      (insert "$ hello")
      (let ((ghostel--cursor-char-pos (point-max)))
        (put-text-property (point-min) (point-max)
                           'ghostel-input t)
        (funcall body-fn)))))

(defun helixel-test-ghostel--with-input (text body-fn)
  "Like `helixel-test-ghostel--with-prompt' but with input TEXT.
Cursor sits after \"$ \" (before the typed TEXT)."
  (with-temp-buffer
    (let ((helixel-ghostel-mode t)
          (ghostel--input-mode 'semi-char)
          (ghostel--term (gensym "fake-term"))
          (ghostel--process nil)
          (ghostel--term-rows 5)
          (ghostel--cursor-pos '(7 . 0))
          (inhibit-read-only t))
      (insert "$ ")
      (let ((prompt-end (point)))
        (insert text)
        (let ((ghostel--cursor-char-pos prompt-end))
          (put-text-property (point-min) (point-max)
                             'ghostel-input t)
          (funcall body-fn))))))

(defun helixel-test-ghostel--stub-suggestion (beg end)
  "Paint [BEG, END) as a grey autosuggestion run.
Applies `face' properties with an inverse-video cursor cell at BEG, the
shape `ghostel--suggestion-p' expects; grey-detection is stubbed at the
color level by painting with the same face ghostel's helper reads."
  (put-text-property beg end 'face
                     (list :foreground "grey40")))

;;; Guard predicates

(ert-deftest helixel-test-ghostel-guards-off-outside-mode ()
  "Predicates return nil when `helixel-ghostel-mode' is off."
  (with-temp-buffer
    (let ((helixel-ghostel-mode nil)
          (ghostel--input-mode 'semi-char)
          (ghostel--term t)
          (ghostel--process nil))
      (should-not (helixel-ghostel--terminal-live-p))
      (should-not (helixel-ghostel--prompt-active-p))
      (should-not (helixel-ghostel--editing-p)))))

(ert-deftest helixel-test-ghostel-terminal-live-with-pty-out ()
  "A ghostel buffer with a pty-out writer is live without a subprocess.
Regression: the tmux integration sets `ghostel--pty-out-function' and
leaves `ghostel--process' nil, so `helixel-ghostel--terminal-live-p'
must accept either writer (the same two-writer form as ghostel's own
`ghostel--insert-forwarding-live-p')."
  (with-temp-buffer
    (let ((helixel-ghostel-mode t)
          (ghostel--input-mode 'semi-char)
          (ghostel--term (gensym "term"))
          (ghostel--process nil)
          (ghostel--pty-out-function #'ignore))
      ;; `terminal-live-p' only tests `ghostel--term' for non-nil, so
      ;; a gensym stands in for the live C handle without entering C.
      (should (helixel-ghostel--terminal-live-p))
      ;; prompt-active additionally needs alt-screen off; stub it.
      (cl-letf (((symbol-function 'ghostel-alt-screen-p)
                 (lambda () nil)))
        (should (helixel-ghostel--prompt-active-p))))))

(ert-deftest helixel-test-ghostel-guards-line-mode ()
  "Line-mode predicate recognizes valid input markers."
  (with-temp-buffer
    (let ((helixel-ghostel-mode t)
          (ghostel--input-mode 'line)
          (inhibit-read-only t))
      (insert "abc")
      (let ((ghostel--line-input-start (point-min-marker))
            (ghostel--line-input-end (point-max-marker)))
        (should (helixel-ghostel--line-mode-active-p))
        (should (helixel-ghostel--editing-p))))))

;;; Input boundaries

(ert-deftest helixel-test-ghostel-input-end-region ()
  "`helixel-ghostel--input-end' follows the `ghostel-input' region."
  (helixel-test-ghostel--with-prompt
   (lambda ()
     (should (= (helixel-ghostel--input-end) (point-max))))))

(ert-deftest helixel-test-ghostel-input-end-no-region-strips-padding ()
  "Without a `ghostel-input' region, trailing spaces are stripped.
The strip never passes the live cursor: `$ hi␣␣␣' with the cursor after
`hi' reports the input end at position 5 (after `hi')."
  (with-temp-buffer
    (let ((helixel-ghostel-mode t)
          (ghostel--input-mode 'semi-char)
          (ghostel--term t)
          (ghostel--process nil)
          (inhibit-read-only t))
      (insert "$ hi   ")
      (let ((cursor (progn (goto-char 4) (point)))
            (ghostel--cursor-char-pos nil))
        ;; No region; padding "   " after "hi" is not typed input.
        (setq ghostel--cursor-char-pos cursor)
        (goto-char (point-max))
        (should (= (helixel-ghostel--input-end) 5))))))

(ert-deftest helixel-test-ghostel-input-end-empty-prompt-keeps-cursor ()
  "On an empty prompt the padding strip cannot land inside the prompt."
  (with-temp-buffer
    (let ((helixel-ghostel-mode t)
          (ghostel--input-mode 'semi-char)
          (ghostel--term t)
          (ghostel--process nil)
          (inhibit-read-only t))
      (insert "$ ")
      (let ((cursor (point-max))
            (ghostel--cursor-char-pos nil))
        (setq ghostel--cursor-char-pos cursor)
        (goto-char (point-max))
        (should (= (helixel-ghostel--input-end) cursor))))))

(ert-deftest helixel-test-ghostel-input-end-excludes-suggestion ()
  "A trailing grey autosuggestion is excluded from the input end."
  (helixel-test-ghostel--with-input
   "cd ~/src"
   (lambda ()
     ;; Paint an autosuggestion past the typed input: "foo/bar".
     (let ((typed-end (point-max))
           (sug-end (progn (insert "foo/bar") (point))))
       (helixel-test-ghostel--stub-suggestion typed-end sug-end)
       (should (eq (helixel-ghostel--input-end) typed-end))
       (should-not (= (helixel-ghostel--input-end) sug-end))))))

(ert-deftest helixel-test-ghostel-clamp-basic ()
  "`helixel-ghostel--clamp' keeps the range inside the input."
  (helixel-test-ghostel--with-input
   "echo hi"
   (lambda ()
     (let* ((start (point-min))   ; prompt start
            (end (point-max))
            (clamped (helixel-ghostel--clamp start end)))
       ;; The prompt boundary start ($ at 1, typed input from 3) — with a
       ;; ghostel-input region but no `ghostel-input-start-point' data, the
       ;; low side stays unclamped; the high side caps at input end.
       (should (= (cdr clamped) end))))))

(ert-deftest helixel-test-ghostel-clamp-empty-range-stays-empty ()
  "Clamping an empty range never inverts it."
  (helixel-test-ghostel--with-prompt
   (lambda ()
     (goto-char (point-max))
     (let ((clamped (helixel-ghostel--clamp (point) (point))))
       (should (= (car clamped) (cdr clamped)))))))

;;; Selection clamp (OSC 133 boundaries)

(defun helixel-test-ghostel--with-osc-row (body-fn)
  "Run BODY-FN on a cursor row with OSC 133-tagged cells.
The row is `$ echo hi   ': the prompt prefix carries `ghostel-prompt',
the typed input `ghostel-input', and the trailing padding is untagged.
The terminal cursor sits after the typed input.  The terminal-level
guards (`helixel-ghostel--terminal-live-p', `ghostel-alt-screen-p')
are stubbed so `helixel-ghostel--prompt-active-p' is t."
  (with-temp-buffer
    (let ((helixel-ghostel-mode t)
          (ghostel--input-mode 'semi-char)
          (ghostel--term t)
          (ghostel--process nil)
          (ghostel--term-rows 5)
          (ghostel--cursor-pos '(10 . 0))
          (transient-mark-mode t)
          (inhibit-read-only t))
      (insert "$ ")
      (put-text-property (point-min) (point) 'ghostel-prompt t)
      (insert "echo hi")
      (let ((cursor (point)))
        (insert "   ")
        (let ((ghostel--cursor-char-pos cursor))
          (cl-letf (((symbol-function 'helixel-ghostel--terminal-live-p)
                     (lambda () t))
                    ((symbol-function 'ghostel-alt-screen-p)
                     (lambda () nil)))
            (funcall body-fn cursor)))))))

(ert-deftest helixel-test-ghostel-clamp-range-skips-prompt-and-padding ()
  "`helixel-ghostel--clamp-to-input-range' clamps cursor-row endpoints.
The prompt prefix and the trailing padding never join the range, while
a scrollback row above the prompt stays whole."
  (helixel-test-ghostel--with-osc-row
   (lambda (cursor)
     ;; Full-row selection: prompt skipped on the left, padding on the
     ;; right.
     (let ((clamped (helixel-ghostel--clamp-to-input-range
                     (point-min) (point-max))))
       (should (= (car clamped) 3))
       (should (= (cdr clamped) cursor)))
     ;; A range wholly inside the prompt collapses to an empty span at
     ;; the prompt boundary.
     (let ((clamped (helixel-ghostel--clamp-to-input-range 1 2)))
       (should (= (car clamped) 3))
       (should (= (car clamped) (cdr clamped))))
     ;; A scrollback row above the prompt is untouched.
     (goto-char (point-min))
     (insert "output\n")
     (goto-char (point-min))
     (let ((row-end (line-end-position)))
       (let ((clamped (helixel-ghostel--clamp-to-input-range 1 row-end)))
         (should (= (car clamped) 1))
         (should (= (cdr clamped) row-end)))))))

(ert-deftest helixel-test-ghostel-clamp-selection-skips-prompt ()
  "`helixel-ghostel--clamp-selection' moves mark and point inward.
The `x' selection ends up covering the typed input only, and the
region stays active with mark before point."
  (helixel-test-ghostel--with-osc-row
   (lambda (cursor)
     (push-mark (point-min) t t)
     (goto-char (point-max))
     (helixel-ghostel--clamp-selection)
     (should (= (mark t) 3))
     (should (= (point) cursor))
     (should mark-active))))

(ert-deftest helixel-test-ghostel-clamp-selection-keeps-scrollback ()
  "Selection endpoints off the cursor row are left alone.
`X' from the prompt row upward selects whole scrollback rows plus the
typed input of the prompt row."
  (helixel-test-ghostel--with-osc-row
   (lambda (cursor)
     (goto-char (point-min))
     (insert "output\n")
     ;; The insert shifts the prompt row; the reported cursor moves
     ;; with it.
     (let* ((shift (length "output\n"))
            (ghostel--cursor-char-pos (+ cursor shift))
            (new-cursor (+ cursor shift)))
       (let ((scroll-end (progn (goto-char (point-min))
                                (line-end-position))))
         (push-mark (point-min) t t)
         (goto-char (point-max))
         (helixel-ghostel--clamp-selection)
         (should (= (mark t) (point-min)))
         (should (= (point) new-cursor))
         ;; The scrollback row's end is inside the clamped selection:
         ;; only the prompt-row endpoints moved.
         (should (< scroll-end (point))))))))

(ert-deftest helixel-test-ghostel-select-line-skips-prompt ()
  "`x' on a live prompt selects the typed input, not the whole row.
The remapped `helixel-ghostel-select-line' runs the vanilla selection
and then clamps the cursor-row endpoints to the OSC 133 boundaries."
  (helixel-test-ghostel--with-osc-row
   (lambda (cursor)
     (goto-char (point-min))
     (helixel-ghostel-select-line 1)
     (should (= (mark t) 3))
     (should (= (point) cursor))
     (should helixel-ghostel--sel-overlay))))

(ert-deftest helixel-test-ghostel-select-line-off-prompt-falls-back ()
  "Off a live prompt `helixel-ghostel-select-line' is vanilla `x'.
The selection covers the full rows — no clamping."
  (helixel-test-ghostel--with-osc-row
   (lambda (_cursor)
     (goto-char (point-min))
     (cl-letf (((symbol-function 'helixel-ghostel--prompt-active-p)
                (lambda () nil)))
       (helixel-ghostel-select-line 1)
       (should (= (mark t) (point-min)))
       (should (= (point) (point-max)))
       (should-not helixel-ghostel--sel-overlay)))))

(ert-deftest helixel-test-ghostel-y-skips-prompt-and-padding ()
  "`y' copies typed input only: prompt and padding stay out.
`helixel-ghostel-kill-ring-save' consumes the range through
`helixel-ghostel--maybe-visual-range', whose per-endpoint clamp drops
the prompt prefix and the trailing padding the vanilla `x' selection
covers."
  (helixel-test-ghostel--with-osc-row
   (lambda (_cursor)
     (push-mark (point-min) t t)
     (goto-char (point-max))
     (let ((kill-ring nil)
           (kill-ring-yank-pointer nil))
       (helixel-ghostel-kill-ring-save)
       (should (string= (current-kill 0) "echo hi"))))))

(ert-deftest helixel-test-ghostel-y-after-region-cleared ()
  "`y' copies after a ghostel redraw cleared the region.
The mark survives the redraw but `mark-active' does not; the line
`helixel--pending-sel' left by `x' must still rebuild the operator
range from the mark and point, or `x' followed by `y' copies nothing."
  (helixel-test-ghostel--with-osc-row
   (lambda (_cursor)
     (goto-char (point-min))
     (helixel-ghostel-select-line)
     (deactivate-mark)
     (let ((kill-ring nil)
           (kill-ring-yank-pointer nil))
       (helixel-ghostel-kill-ring-save)
       (should (string= (current-kill 0) "echo hi"))))))

(ert-deftest helixel-test-ghostel-y-clears-selection-overlay ()
  "`y' exits visual and drops the selection highlight.
`helixel-clear-data' deactivates the mark, but the explicit overlay
painted by the ghostel selection survives it — `y' must clear the
overlay too, like the delete paths do."
  (helixel-test-ghostel--with-osc-row
   (lambda (_cursor)
     (goto-char (point-min))
     (helixel-ghostel-select-line)
     (should helixel-ghostel--sel-overlay)
     (let ((kill-ring nil)
           (kill-ring-yank-pointer nil))
       (helixel-ghostel-kill-ring-save)
       (should (string= (current-kill 0) "echo hi"))
       (should-not helixel-ghostel--sel-overlay)
       (should-not (region-active-p))))))

(ert-deftest helixel-test-ghostel-clamp-selection-without-region ()
  "`helixel-ghostel--clamp-selection' runs on mark and point alone.
The redraw that clears the region must not skip the clamp: the mark
still moves to the prompt boundary and point to the typed-input end."
  (helixel-test-ghostel--with-osc-row
   (lambda (cursor)
     (push-mark (point-min) t t)
     (goto-char (point-max))
     (deactivate-mark)
     (helixel-ghostel--clamp-selection)
     (should (= (mark t) 3))
     (should (= (point) cursor)))))

(ert-deftest helixel-test-ghostel-input-end-trims-styled-suffix ()
  "Without OSC tagging a styled right prompt is not typed input.
The padding strip alone would keep `<ghostel ✗>'-style suffixes; the
styled-suffix trim drops them when only whitespace separates the run
from the live cursor."
  (with-temp-buffer
    (let ((helixel-ghostel-mode t)
          (ghostel--input-mode 'semi-char)
          (ghostel--term t)
          (ghostel--process nil)
          (ghostel--term-rows 5)
          (ghostel--cursor-pos '(10 . 0))
          (inhibit-read-only t))
      (insert "$ ")
      (put-text-property (point-min) (point) 'ghostel-prompt t)
      (insert "echo hi")
      (let ((cursor (point)))
        (insert "      ")
        (insert (propertize "<ghostel ✗>"
                            'face '(:inherit ghostel-bold
                                    :foreground "#d73838")))
        (let ((ghostel--cursor-char-pos cursor))
          ;; No `ghostel-input' region anywhere on the row: the
          ;; fallback path runs, and the styled suffix is dropped.
          (should (eq (helixel-ghostel--input-end) cursor)))))))

(ert-deftest helixel-test-ghostel-input-end-keeps-styled-typed-text ()
  "A styled run touching the cursor is typed input, not decoration.
Mid-line editing leaves syntax-highlighted text right of the cursor
with no whitespace gap; the trim must not cut it."
  (with-temp-buffer
    (let ((helixel-ghostel-mode t)
          (ghostel--input-mode 'semi-char)
          (ghostel--term t)
          (ghostel--process nil)
          (ghostel--term-rows 5)
          (ghostel--cursor-pos '(10 . 0))
          (inhibit-read-only t))
      (insert "$ echo hi")
      (let ((cursor (point)))
        (insert (propertize "world"
                            'face '(:foreground "#d73838")))
        (let ((ghostel--cursor-char-pos cursor))
          (should (eq (helixel-ghostel--input-end)
                      (point-max))))))))

;;; Line-mode clamp

(ert-deftest helixel-test-ghostel-line-mode-clamp-linewise ()
  "A linewise range becomes exclusive inside line-mode input."
  (with-temp-buffer
    (let ((helixel-ghostel-mode t)
          (ghostel--input-mode 'line)
          (inhibit-read-only t))
      (insert "RO$ input")
      (let ((ghostel--line-input-start (progn (goto-char 4) (point-marker)))
            (ghostel--line-input-end (point-max-marker)))
        (pcase-let* ((`(,b ,e ,type)
                      (helixel-ghostel--line-mode-clamp 1 (point-max) 'line)))
          (should (= b 4))
          (should (= e (point-max)))
          (should (eq type 'exclusive)))))))

(ert-deftest helixel-test-ghostel-line-mode-clamp-untouched ()
  "A range outside the input is returned unchanged; block passes too."
  (with-temp-buffer
    (let ((helixel-ghostel-mode t)
          (ghostel--input-mode 'line)
          (inhibit-read-only t))
      (insert "RO$ input")
      (let ((ghostel--line-input-start (progn (goto-char 4) (point-marker)))
            (ghostel--line-input-end (point-max-marker)))
        (pcase-let* ((`(,b ,e ,type)
                      (helixel-ghostel--line-mode-clamp 1 2 'char)))
          (should (and (= b 1) (= e 2) (eq type 'char))))
        (pcase-let* ((`(,b ,e ,type)
                      (helixel-ghostel--line-mode-clamp 1 2 'block)))
          (should (and (= b 1) (= e 2) (eq type 'block))))))))

;;; ESC routing

(ert-deftest helixel-test-ghostel-escape-mode-toggle ()
  "`helixel-ghostel-toggle-send-escape' cycles and sets modes.
Called with `call-interactively' so the interactive prefix form
samples the let-bound `current-prefix-arg'."
  (with-temp-buffer
    (let ((helixel-ghostel-mode t)
          (helixel-ghostel--escape-mode 'auto)
          (ghostel--term nil))
      (cl-letf (((symbol-function 'ghostel-alt-screen-p) (lambda () nil)))
        ;; From auto, off alt-screen: toggle goes to terminal.
        (let ((current-prefix-arg nil))
          (call-interactively #'helixel-ghostel-toggle-send-escape))
        (should (eq helixel-ghostel--escape-mode 'terminal))
        ;; From terminal: back to auto.
        (call-interactively #'helixel-ghostel-toggle-send-escape)
        (should (eq helixel-ghostel--escape-mode 'auto))
        ;; Numeric 1/2/3.
        (let ((current-prefix-arg 3))
          (call-interactively #'helixel-ghostel-toggle-send-escape))
        (should (eq helixel-ghostel--escape-mode 'helixel))))))

(ert-deftest helixel-test-ghostel-escape-helixel-exits-to-normal ()
  "The `helixel' routing exits insert state to normal."
  (with-temp-buffer
    (let ((helixel-ghostel-mode t)
          (helixel-ghostel--escape-mode 'helixel)
          (ghostel--term nil))
      (setq-local helixel--current-state 'insert)
      (helixel-ghostel--escape)
      (should (eq helixel--current-state 'normal)))))

(ert-deftest helixel-test-ghostel-escape-terminal-sends-escape ()
  "The `terminal' routing sends an escape key event to the PTY.
The PTY write is stubbed; we assert the path ran and no state change."
  (with-temp-buffer
    (let ((helixel-ghostel-mode t)
          (helixel-ghostel--escape-mode 'terminal)
          (ghostel--term t)
          (sent nil))
      (setq-local helixel--current-state 'insert)
      (cl-letf (((symbol-function 'ghostel--on-user-input) #'ignore)
                ((symbol-function 'ghostel--send-encoded)
                 (lambda (key _mods)
                   (push key sent))))
        (helixel-ghostel--escape)
        (should (equal sent '("escape")))
        (should (eq helixel--current-state 'insert))))))

;;; Paste / replace PTY routing

(defvar helixel-test-ghostel--pty-keys nil
  "Key names sent to the PTY by the paste fixture stubs.
Each element is (KEY . MODS) as passed to `ghostel--send-encoded'.")

(defvar helixel-test-ghostel--pasted nil
  "Texts pasted by the paste fixture's `ghostel--paste-text' stub.")

(defvar helixel-test-ghostel--pty-cursor nil
  "Simulated shell cursor cell for the paste fixture.
The echo reports this as `ghostel--cursor-char-pos'; navigation keys
and pastes advance it like a real shell line editor would."
  )

(defun helixel-test-ghostel--pty-backspaces ()
  "Count backspace keys recorded by the paste fixture."
  (cl-count "backspace" helixel-test-ghostel--pty-keys
            :test #'equal :key #'car))

(defun helixel-test-ghostel--pty-rights ()
  "Count right-arrow keys recorded by the paste fixture."
  (cl-count "right" helixel-test-ghostel--pty-keys
            :test #'equal :key #'car))

(defun helixel-test-ghostel--pty-lefts ()
  "Count left-arrow keys recorded by the paste fixture."
  (cl-count "left" helixel-test-ghostel--pty-keys
            :test #'equal :key #'car))

(defun helixel-test-ghostel--with-paste (body-fn)
  "Run BODY-FN on a live prompt with a kill ring, cursor at input start.
The rendered row is \"$ foo bar baz\"; the shell cursor sits at the
input start (pos 3, after the \"$ \" prompt) while Emacs `point' can
roam.  PTY writes are recorded in `helixel-test-ghostel--pty-keys'
and `helixel-test-ghostel--pasted'.  The simulated shell cursor
\(`helixel-test-ghostel--pty-cursor') moves one cell per right/left
arrow or backspace and advances by the pasted length per paste; the
`--sync-render' stub reports it, the way a real echo would.  The kill
ring holds \"XX\" so `p'/`P'/`r' have text to paste."
  (setq transient-mark-mode t)
  (with-temp-buffer
    (let ((helixel-ghostel-mode t)
          (ghostel--input-mode 'semi-char)
          ;; A plain non-nil symbol stands in for the live C term handle:
          ;; ghostel helpers test only for non-nil, and `setopt'-style
          ;; gensyms would break `user-ptrp' C calls (e.g.
          ;; `ghostel--filter-soft-wraps').
          (ghostel--term t)
          (ghostel--process nil)
          (ghostel--term-rows 5)
          (ghostel--cursor-pos '(3 . 0))
          (ghostel--cursor-char-pos 3)
          (kill-ring (list "XX"))
          (kill-ring-yank-pointer (list "XX"))
          (helixel--current-register nil)
          (helixel-test-ghostel--pty-keys nil)
          (helixel-test-ghostel--pasted nil)
          (helixel-test-ghostel--pty-cursor 3)
          (inhibit-read-only t))
      (insert "$ foo bar baz")
      (put-text-property (point-min) (point-max) 'ghostel-input t)
      (goto-char 3)
      (cl-letf (((symbol-function 'helixel-ghostel--terminal-live-p)
                 (lambda () t))
                ((symbol-function 'ghostel-alt-screen-p)
                 (lambda () nil))
                ((symbol-function 'ghostel--send-encoded)
                 (lambda (key mods)
                   (push (cons key mods) helixel-test-ghostel--pty-keys)
                   (pcase key
                     ("right"
                      (setq helixel-test-ghostel--pty-cursor
                            (min (1+ helixel-test-ghostel--pty-cursor)
                                 (point-max))))
                     ("left"
                      (setq helixel-test-ghostel--pty-cursor
                            (max (1- helixel-test-ghostel--pty-cursor)
                                 (point-min))))
                     ("backspace"
                      (setq helixel-test-ghostel--pty-cursor
                            (max (1- helixel-test-ghostel--pty-cursor)
                                 (point-min)))))))
                ((symbol-function 'ghostel--paste-text)
                 (lambda (text)
                   (push text helixel-test-ghostel--pasted)
                   ;; The shell inserts at its cursor cell; the cursor
                   ;; ends up after the pasted text.  The fixture's
                   ;; row does not grow, so the cursor stays inside
                   ;; the buffer.
                   (setq helixel-test-ghostel--pty-cursor
                         (min (+ helixel-test-ghostel--pty-cursor
                                 (length text))
                              (point-max)))))
                ((symbol-function 'helixel-ghostel--sync-render)
                 (lambda ()
                   (setq ghostel--cursor-char-pos
                         helixel-test-ghostel--pty-cursor)))
                ((symbol-function 'helixel-ghostel--sync-render-quiescent)
                 (lambda (&optional _deadline)
                   (setq ghostel--cursor-char-pos
                         helixel-test-ghostel--pty-cursor)))
                ((symbol-function 'helixel-ghostel--reset-cursor-point)
                 (lambda ()
                   (goto-char ghostel--cursor-char-pos))))
        (funcall body-fn)))))

(ert-deftest helixel-test-ghostel-p-pastes-after-selection-over-pty ()
  "`p' with a selection drives the shell cursor past it, then pastes.
Regression: the paste always landed at the stale PTY cursor (input
start) instead of first navigating to the selection end, and left
Emacs point behind.  Now: three right arrows reach the selection end
\(pos 6), the text is pasted there, and point follows the echo."
  (helixel-test-ghostel--with-paste
   (lambda ()
     ;; Select "foo" [3,6]: mark at 3, point at 6.
     (push-mark 3 t t)
     (goto-char 6)
     (let ((this-command 'helixel-ghostel-yank))
       (call-interactively #'helixel-ghostel-yank))
     (should (equal helixel-test-ghostel--pasted '("XX")))
     (should (= (helixel-test-ghostel--pty-rights) 3))
     (should (= (helixel-test-ghostel--pty-backspaces) 0))
     ;; The shell cursor sits after the pasted text (6 + 2), and
     ;; Emacs point follows it — no stale desync.
     (should (= (point) 8))
     (should (= ghostel--cursor-char-pos 8)))))

(ert-deftest helixel-test-ghostel-P-pastes-before-selection-over-pty ()
  "`P' with a selection pastes at the selection START (Helix semantics).
Regression: `P' pasted at point (the selection end).  Now the shell
cursor is driven to the selection start — no right arrows — and the
text lands before the selected span."
  (helixel-test-ghostel--with-paste
   (lambda ()
     (push-mark 3 t t)
     (goto-char 6)
     (let ((this-command 'helixel-ghostel-yank-before))
       (call-interactively #'helixel-ghostel-yank-before))
     (should (equal helixel-test-ghostel--pasted '("XX")))
     (should (= (helixel-test-ghostel--pty-rights) 0))
     ;; Pasted at cell 3; the shell cursor ends after "XX" (pos 5)
     ;; and Emacs point follows it.
     (should (= (point) 5)))))

(ert-deftest helixel-test-ghostel-p-no-selection-pastes-at-shell-cursor ()
  "`p' without a selection pastes at the live shell cursor.
The shell cursor is the Helix selection — wherever the user last
left the shell, not wherever Emacs point roams.  Anchoring at
point instead drove the shell cursor across the input first; after
scrolling the scrollback the clamp landed at the input start and
the paste went before the typed input.  Now: no navigation at all
— the shell INSERTS at its cursor cell, so the text lands right
after the existing input with no cursor move (a right arrow would
accept a trailing zsh-autosuggestions suggestion)."
  (helixel-test-ghostel--with-paste
   (lambda ()
     (goto-char 5)
     (let ((this-command 'helixel-ghostel-yank))
       (call-interactively #'helixel-ghostel-yank))
     (should (equal helixel-test-ghostel--pasted '("XX")))
     ;; The shell cursor (3) is the anchor; the shell inserts there —
     ;; no right arrow at all.
     (should (= (helixel-test-ghostel--pty-rights) 0))
     ;; The shell cursor sits after the pasted text (3 + 2), and
     ;; Emacs point follows it.
     (should (= (point) 5))))
  (helixel-test-ghostel--with-paste
   (lambda ()
     ;; Point already at the cursor (3): same result.
     (let ((this-command 'helixel-ghostel-yank))
       (call-interactively #'helixel-ghostel-yank))
     (should (equal helixel-test-ghostel--pasted '("XX")))
     (should (= (helixel-test-ghostel--pty-rights) 0))
     (should (= (point) 5)))))

(ert-deftest helixel-test-ghostel-p-returns-to-shell-cursor-from-scrollback ()
  "`p' from a roamed-away point pastes after the shell's typed input.
Regression for the user's scenario: type `hello' at the prompt,
roam point into the scrollback (or another section of the buffer)
and copy text there, then press `p'.  The old point-anchored path
clamped the anchor to the input start, so the text landed BEFORE
`hello'.  Now the shell's true cursor is the anchor: the paste
goes after the typed text with no navigation, and point comes
back to the shell."
  (helixel-test-ghostel--with-paste
   (lambda ()
     ;; Typed input ends at 14; the shell cursor sits at its end as
     ;; after typing `hello' and `A' (pos 14).  Point roams the
     ;; scrollback (pos 4).
     (setq helixel-test-ghostel--pty-cursor (point-max)
           ghostel--cursor-char-pos (point-max))
     (goto-char 4)
     (let ((this-command 'helixel-ghostel-yank))
       (call-interactively #'helixel-ghostel-yank))
     ;; No drift toward point — pasted after the shell cursor's
     ;; cell (14, the typed-input end); the cursor is already at
     ;; the clamped anchor, so no navigation happens.  The echo
     ;; reports the cursor past the input end; point is clamped
     ;; back into it.
     (should (= (helixel-test-ghostel--pty-rights) 0))
     (should (= (helixel-test-ghostel--pty-lefts) 0))
     (should (= (point) (helixel-ghostel--input-end)))))
  (helixel-test-ghostel--with-paste
   (lambda ()
     ;; The shell cursor parked mid-input (after "he", pos 5): the
     ;; paste inserts AT that cell (no cursor move), not before the
     ;; typed input and not at roaming point.
     (setq helixel-test-ghostel--pty-cursor 5
           ghostel--cursor-char-pos 5)
     (goto-char 9)
     (let ((this-command 'helixel-ghostel-yank))
       (call-interactively #'helixel-ghostel-yank))
     (should (= (helixel-test-ghostel--pty-rights) 0))
     (should (= (point) 7)))))

(ert-deftest helixel-test-ghostel-p-count-pastes-repeat-in-place ()
  "A counted `p' re-pastes at the same cell (no per-count drift)."
  (helixel-test-ghostel--with-paste
   (lambda ()
     (let ((current-prefix-arg 2)
           (this-command 'helixel-ghostel-yank))
       (call-interactively #'helixel-ghostel-yank))
     (should (equal helixel-test-ghostel--pasted '("XX" "XX")))
     (should (= (helixel-test-ghostel--pty-rights) 0)))))

(ert-deftest helixel-test-ghostel-p-at-input-end-clamps-anchor ()
  "`p' past the input end clamps the paste cell to the input end.
The shell cursor never walks onto padding or a trailing
autosuggestion.  Without a selection the shell cursor itself is the
anchor, so only a stale position past the typed input (shell echo
not caught up) needs the clamp."
  (helixel-test-ghostel--with-paste
   (lambda ()
     (goto-char (point-max))
     ;; The stale shell cursor sits past the input end (on padding);
     ;; the anchor is clamped to the input end before the paste.
     (setq helixel-test-ghostel--pty-cursor (point-max)
           ghostel--cursor-char-pos (point-max))
     (let ((this-command 'helixel-ghostel-yank))
       (call-interactively #'helixel-ghostel-yank))
     (should (equal helixel-test-ghostel--pasted '("XX")))
     ;; The cursor is already at the clamped anchor: no navigation.
     (should (= (helixel-test-ghostel--pty-rights) 0))
     (should (= (helixel-test-ghostel--pty-lefts) 0))
     (should (= (point) (helixel-ghostel--input-end)))))
  (helixel-test-ghostel--with-paste
   (lambda ()
     ;; Point at the input start while the shell cursor sits at the
     ;; input end: the shell cursor is the anchor, so the paste lands
     ;; at the end of the typed input with no leftward navigation;
     ;; point is clamped back to the input end after the echo.
     (setq helixel-test-ghostel--pty-cursor (point-max)
           ghostel--cursor-char-pos (point-max))
     (goto-char 5)
     (let ((this-command 'helixel-ghostel-yank))
       (call-interactively #'helixel-ghostel-yank))
     (should (= (helixel-test-ghostel--pty-rights) 0))
     (should (= (helixel-test-ghostel--pty-lefts) 0))
     (should (= (point) (helixel-ghostel--input-end))))))

(ert-deftest helixel-test-ghostel-paste-without-cursor-pos-skips-pty ()
  "Paste is refused when the terminal cursor position is unknown.
Regression: `goto-input-position' silently no-ops without
`ghostel--cursor-pos' (tmux bridge), so the paste landed at the stale
PTY cursor and corrupted the input.  Now nothing is pasted."
  (helixel-test-ghostel--with-paste
   (lambda ()
     (let ((ghostel--cursor-pos nil))
       (let ((this-command 'helixel-ghostel-yank))
         (call-interactively #'helixel-ghostel-yank))
       (should (null helixel-test-ghostel--pasted))
       (should (= (helixel-test-ghostel--pty-rights) 0))
       (should (= (point) 3))))))

(ert-deftest helixel-test-ghostel-replace-pastes-at-selection-over-pty ()
  "`r' with a selection replaces it over the PTY and resyncs point.
Regression: the delete landed correctly (backspaces navigate), but
Emacs point stayed behind after the bracketed paste while the shell
cursor moved, so the next motion measured its delta from a stale
cell.  Now point follows the echo cursor to the end of the paste."
  (helixel-test-ghostel--with-paste
   (lambda ()
     (push-mark 3 t t)
     (goto-char 6)
     (let ((this-command 'helixel-ghostel-replace))
       (call-interactively #'helixel-ghostel-replace))
     (should (equal helixel-test-ghostel--pasted '("XX")))
     ;; The delete drove 3 rights + 3 backspaces over the PTY; the
     ;; paste lands at the delete position and the shell cursor ends
     ;; after the pasted text (pos 5), with Emacs point following.
     (should (= (helixel-test-ghostel--pty-backspaces) 3))
     (should (= (helixel-test-ghostel--pty-rights) 3))
     (should (= (point) 5))))
  ;; No selection: the kill ring text is pasted at point (vanilla
  ;; `helixel-replace' default), not silently dropped.
  (helixel-test-ghostel--with-paste
   (lambda ()
     (goto-char 5)
     (let ((this-command 'helixel-ghostel-replace))
       (call-interactively #'helixel-ghostel-replace))
     (should (equal helixel-test-ghostel--pasted '("XX")))
     (should (= (helixel-test-ghostel--pty-backspaces) 0)))))

(ert-deftest helixel-test-ghostel-replace-char-routes-over-pty ()
  "`R' drives the shell cursor to the range before replacing.
Regression: `R' deleted the clamped range with backspaces only when
the cursor already sat inside the range, and left point desynced
after the paste.  Now the backspace position is navigated to first
and point follows the echo."
  (helixel-test-ghostel--with-paste
   (lambda ()
     (goto-char 6)
     (cl-letf (((symbol-function 'read-char) (lambda (_) ?z)))
       (let ((this-command 'helixel-ghostel-replace-char))
         (call-interactively #'helixel-ghostel-replace-char)))
     ;; Point 6 had no selection: one character ("o") replaced by z.
     (should (equal helixel-test-ghostel--pasted '("z")))
     (should (= (helixel-test-ghostel--pty-backspaces) 1))
     ;; Navigation: 4 rights from the cursor (3) to the backspace
     ;; position (7, past the char at point 6).
     (should (= (helixel-test-ghostel--pty-rights) 4))
     (should (= (point) 7)))))

(ert-deftest helixel-test-ghostel-replace-without-cursor-pos-skips-pty ()
  "`r'/`R' are refused when the terminal cursor position is unknown.
Nothing is deleted or pasted — the backspaces would land at the stale
PTY cursor and corrupt the input."
  (helixel-test-ghostel--with-paste
   (lambda ()
     (push-mark 3 t t)
     (goto-char 6)
     (let ((ghostel--cursor-pos nil)
           (this-command 'helixel-ghostel-replace))
       (call-interactively #'helixel-ghostel-replace))
     (should (null helixel-test-ghostel--pasted))
     (should (= (helixel-test-ghostel--pty-backspaces) 0)))))

;;; Fallback dispatch

(ert-deftest helixel-test-ghostel-kill-falls-back-outside-prompt ()
  "`helixel-ghostel-kill' degrades to `helixel-kill' off the terminal."
  (with-temp-buffer
    (let ((helixel-ghostel-mode nil)
          (inhibit-read-only t)
          (ran nil))
      (insert "hello world")
      (goto-char (point-min))
      (cl-letf (((symbol-function 'helixel-kill)
                 (lambda () (interactive) (setq ran t))))
        (helixel-ghostel-kill))
      (should ran)
      (should (string= (buffer-string) "hello world")))))

;;; Keymap entries

(ert-deftest helixel-test-ghostel-keymap-remaps ()
  "Every intended remap entry resolves to its helixel-ghostel variant."
  (let ((pairs '(([remap helixel-kill] . helixel-ghostel-kill)
                 ([remap helixel-delete] . helixel-ghostel-delete)
                 ([remap helixel-delete-backward-char]
                  . helixel-ghostel-delete-backward-char)
                 ([remap helixel-delete-backward-word]
                  . helixel-ghostel-delete-backward-word)
                 ([remap helixel-change] . helixel-ghostel-change)
                 ([remap helixel-replace-char]
                  . helixel-ghostel-replace-char)
                 ([remap helixel-yank] . helixel-ghostel-yank)
                 ([remap helixel-yank-before] . helixel-ghostel-yank-before)
                 ([remap undo] . helixel-ghostel-undo)
                 ([remap undo-redo] . helixel-ghostel-redo)
                 ([remap helixel-insert-newline]
                  . helixel-ghostel-open-line-below)
                 ([remap helixel-insert-prevline]
                  . helixel-ghostel-open-line-above)
                 ([remap helixel-insert] . helixel-ghostel-insert)
                 ([remap helixel-insert-after] . helixel-ghostel-append)
                 ([remap helixel-insert-beginning-line]
                  . helixel-ghostel-insert-line)
                 ([remap helixel-insert-after-end-line]
                  . helixel-ghostel-append-line)
                 ([remap helixel-next-line] . helixel-ghostel-next-line)
                 ([remap helixel-previous-line]
                  . helixel-ghostel-previous-line)
                 ([remap helixel-go-end-line]
                  . helixel-ghostel-end-of-line)
                 ([remap helixel-go-first-nonwhitespace]
                  . helixel-ghostel-first-non-blank)
                 ([remap helixel-forward-char]
                  . helixel-ghostel-forward-char)
                 ([remap helixel-backward-char]
                  . helixel-ghostel-backward-char)
                 ([remap helixel-select-line]
                  . helixel-ghostel-select-line)
                 ([remap helixel-select-line-up]
                  . helixel-ghostel-select-line-up)
                 ([remap helixel-insert-exit]
                  . helixel-ghostel-insert-exit)
                 ([remap helixel-change-noyank]
                  . helixel-ghostel-change-noyank)
                 ([remap helixel-replace] . helixel-ghostel-replace)
                 ([remap helixel-kill-ring-save]
                  . helixel-ghostel-kill-ring-save)
                 ([remap helixel-indent-left]
                  . helixel-ghostel-indent-left)
                 ([remap helixel-indent-right]
                  . helixel-ghostel-indent-right)
                 ([remap helixel-toggle-case]
                  . helixel-ghostel-toggle-case)
                 ([remap helixel-join-lines] . helixel-ghostel-join-lines)
                 ([remap helixel-comment-toggle]
                  . helixel-ghostel-comment-toggle)
                 ([remap helixel-fill] . helixel-ghostel-fill)
                 ([remap helixel-shell-command]
                  . helixel-ghostel-shell-command)
                 ([remap helixel-swap] . helixel-ghostel-swap)
                 ([remap helixel-yank-pop] . helixel-ghostel-yank-pop))))
    (pcase-dolist (`(,key . ,cmd) pairs)
      (should (eq (lookup-key helixel-ghostel-mode-map key) cmd)))))

(ert-deftest helixel-test-ghostel-keymap-direct-bindings ()
  "Direct bindings: escape dispatch, C-c chords.
`gc'/`[[`/`]]' are normal-state-only now (see
`helixel-test-ghostel-keymap-normal-state-bindings'); they must NOT be
in the always-active mode map, or `g'/`[' become prefix keys and eat
typed characters in insert state."
  (should (eq (lookup-key helixel-ghostel-mode-map "g") nil))
  (should (eq (lookup-key helixel-ghostel-mode-map "[") nil))
  (should (eq (lookup-key helixel-ghostel-mode-map (kbd "<escape>"))
              #'helixel-ghostel--escape))
  (should (eq (lookup-key helixel-ghostel-mode-map (kbd "C-c C-r"))
              #'helixel-ghostel-toggle-send-escape))
  (should (eq (lookup-key helixel-ghostel-mode-map (kbd "C-c <escape>"))
              #'helixel-ghostel-force-normal-state)))

(ert-deftest helixel-test-ghostel-keymap-normal-state-bindings ()
  "`gc'/`[[`/`]]' bind in the helixel normal-state map for ghostel-mode.
Regression: binding them in the mode map shadowed `g'/`[' in insert
state and blocked typing those characters."
  (let* ((entry (assoc (cons 'ghostel-mode 'normal)
                       helixel--mode-keybindings)))
    (should entry)
    (should (eq (lookup-key (cdr entry) "gc")
                #'helixel-ghostel-goto-cursor))))

(ert-deftest helixel-test-ghostel-keymap-insert-forwarders ()
  "Insert-state functional keys forward to the terminal."
  (dolist (key helixel-ghostel--insert-bound-keys)
    (let ((cmd (lookup-key helixel-ghostel-mode-map (kbd key))))
      (should (and cmd (commandp cmd)))))
  ;; escape has its own dispatch, not a forwarder.
  (should (eq (lookup-key helixel-ghostel-mode-map (kbd "<escape>"))
              #'helixel-ghostel--escape)))

(ert-deftest helixel-test-ghostel-keymap-ctrl-passthrough ()
  "Insert-state ctrl keys map to passthrough commands."
  (dolist (key helixel-ghostel--ctrl-passthrough-keys)
    (let ((cmd (lookup-key helixel-ghostel-mode-map
                           (kbd (concat "C-" key)))))
      (should (and cmd (commandp cmd))))))

(ert-deftest helixel-test-ghostel-ctrl-passthrough-no-recursion ()
  "Passthrough fallback must not re-invoke itself (regression).
`helixel-ghostel--insert-ctrl-passthrough' resolves the fallback
binding with `helixel-ghostel-mode-map' removed from
`minor-mode-map-alist'; without that, `key-binding' found the
passthrough command itself again and recursed to
`max-lisp-eval-depth'."
  (with-temp-buffer
    (let ((helixel-ghostel-mode t)
          (inhibit-read-only t)
          (ran nil))
      (insert "line one\nline two")
      (goto-char (point-min))
      (cl-letf (((symbol-function 'next-line)
                 (lambda (_n) (interactive "p")
                   (setq ran t))))
        ;; Not live (process nil) and in insert state: the fallback path
        ;; resolves through the mode-map-stripped alist.
        (setq-local helixel--current-state 'insert)
        (helixel-ghostel--insert-ctrl-passthrough "n")
        (should ran)))))

(ert-deftest helixel-test-ghostel-forward-key-no-recursion ()
  "Functional-key forwarder fallback terminates without recursion.
Same regression class as
`helixel-test-ghostel-ctrl-passthrough-no-recursion': the fallback
resolve happens with the mode map stripped, so even a nil binding
terminates cleanly (never re-enters the forwarder)."
  ;; NOTE: the key vector is bound outside `should-not' — a literal
  ;; kbd call inside the macro hits an Emacs 32 ert-deftest reader
  ;; interaction that makes the whole file fail to load.
  (let ((key (kbd "<backspace>")))
    (with-temp-buffer
      (let ((helixel-ghostel-mode t)
            (inhibit-read-only t))
        (insert "abc")
        (goto-char (point-min))
        (setq-local helixel--current-state 'insert)
        ;; `--fallback-key' looks up the key with the mode map removed;
        ;; in batch the global binding for <backspace> is nil, so this
        ;; exercises the terminate-on-nil path — and, crucially, does
        ;; not re-enter `helixel-ghostel--forward-key'.
        (should-not (helixel-ghostel--fallback-key key))))))

(ert-deftest helixel-test-ghostel-ctrl-passthrough-requires-insert-state ()
  "In normal state, a passthrough key falls back, never sends to PTY."
  (with-temp-buffer
    (let ((helixel-ghostel-mode t)
          (ghostel--input-mode 'semi-char)
          (ghostel--term t)
          (ghostel--process nil)
          (inhibit-read-only t)
          (sent nil))
      (setq-local helixel--current-state 'normal)
      (insert "foo\nbar")
      (goto-char (point-min))
      (cl-letf (((symbol-function 'ghostel--send-encoded)
                 (lambda (key _mods)
                   (push key sent))))
        (helixel-ghostel--insert-ctrl-passthrough "n"))
      (should (null sent)))))

;;; Mode lifecycle

(ert-deftest helixel-test-ghostel-mode-toggle-idempotent ()
  "Mode enable/disable is idempotent and advice-clean."
  (with-temp-buffer
    (ghostel-mode)
    (unwind-protect
        (progn
          (helixel-ghostel-mode 1)
          (should helixel-ghostel-mode)
          (should (buffer-local-value 'helixel--current-state
                                      (current-buffer)))
          (helixel-ghostel-mode -1)
          (should-not helixel-ghostel-mode)
          (should-not (advice-member-p 'helixel-ghostel--around-redraw
                                       'ghostel--redraw))
          ;; Repeat: no double advice, no leftover hooks.
          (helixel-ghostel-mode 1)
          (helixel-ghostel-mode -1)
          (should-not (advice-member-p 'helixel-ghostel--around-redraw
                                       'ghostel--redraw)))
      (helixel-ghostel-mode -1))))

(ert-deftest helixel-test-ghostel-mode-installs-state-hook ()
  "While on, the state-change hook drives readonly switches."
  (with-temp-buffer
    (ghostel-mode)
    (unwind-protect
        (progn
          (helixel-ghostel-mode 1)
          (should (memq 'helixel-ghostel--on-state-change
                        helixel-state-change-hook))
          ;; Normal state pins ghostel's roam-trigger vars off.
          (setq-local helixel--current-state 'normal)
          (helixel-ghostel--sync-readonly-switches)
          (should (local-variable-p 'ghostel-point-leave-input-mode))
          (should (null ghostel-point-leave-input-mode))
          ;; Insert state restores ghostel's defaults.
          (setq-local helixel--current-state 'insert)
          (helixel-ghostel--sync-readonly-switches)
          (should-not (local-variable-p 'ghostel-point-leave-input-mode)))
      (helixel-ghostel-mode -1))))

(ert-deftest helixel-test-ghostel-normal-state-browse-local-map ()
  "Normal/visual/motion states let helixel and global keys beat ghostel.
Semi-char's local map sends nearly every key to the terminal and
shadows the global keymap; non-insert states swap it for
`ghostel-mode-map' (the base map of ghostel's read-only/Emacs modes)
while insert restores terminal capture."
  (with-temp-buffer
    (ghostel-mode)
    (unwind-protect
        (progn
          (helixel-ghostel-mode 1)
          (should (eq (current-local-map) ghostel-semi-char-mode-map))
          ;; Normal state: browse map; M-v falls through to global.
          (helixel--switch-state 'normal)
          (should (eq (current-local-map) ghostel-mode-map))
          (should (eq (key-binding (kbd "M-v")) #'scroll-down-command))
          ;; Visual and motion share the browse map.
          (helixel--switch-state 'visual)
          (should (eq (current-local-map) ghostel-mode-map))
          (helixel--switch-state 'motion)
          (should (eq (current-local-map) ghostel-mode-map))
          ;; Insert restores terminal capture.
          (helixel--switch-state 'insert)
          (should (eq (current-local-map) ghostel-semi-char-mode-map)))
      (helixel-ghostel-mode -1))))

(ert-deftest helixel-test-ghostel-normal-state-leaves-readonly-map ()
  "Copy/Emacs input modes keep their own local map in normal state.
Their keymaps are already browse-friendly (parent `ghostel-mode-map')
and carry fast-exit exit bindings; only semi-char needs the swap."
  (with-temp-buffer
    (ghostel-mode)
    (unwind-protect
        (let ((helixel-ghostel-mode t)
              (ghostel--input-mode 'emacs)
              (inhibit-read-only t))
          (use-local-map ghostel-readonly-mode-map)
          (setq-local helixel--current-state 'normal)
          (helixel-ghostel--sync-local-map)
          (should (eq (current-local-map) ghostel-readonly-mode-map)))
      (helixel-ghostel-mode -1))))

(ert-deftest helixel-test-ghostel-normal-state-map-restored-on-exit ()
  "Leaving the mode or returning to semi-char restores terminal capture.
`ghostel--leave-input-mode' installs the semi-char map; the mode's
:after advice re-swaps it to the browse map while still in normal
state."
  (with-temp-buffer
    (ghostel-mode)
    (unwind-protect
        (progn
          (helixel-ghostel-mode 1)
          (helixel--switch-state 'normal)
          (should (eq (current-local-map) ghostel-mode-map))
          ;; Simulate leaving copy/emacs back to semi-char: the advice
          ;; must re-apply the browse map in normal state.
          (let ((ghostel--input-mode 'emacs))
            (use-local-map ghostel-readonly-mode-map)
            (ghostel--leave-input-mode))
          (should (eq (current-local-map) ghostel-mode-map))
          ;; Disabling the integration restores ghostel's own map.
          (helixel-ghostel-mode -1)
          (should (eq (current-local-map) ghostel-semi-char-mode-map)))
      (helixel-ghostel-mode -1))))

;;; Insert-forwarding state scoping (IME support)

;; Input methods (quail, rimel) refuse to compose while
;; `buffer-read-only' is non-nil: `quail-input-method' and
;; `rimel-input-method' both short-circuit to (list KEY).  Vanilla
;; ghostel keeps the read-only barrier off in live semi-char mode
;; (`ghostel--sync-read-only' mirrors
;; `ghostel--insert-forwarding-live-p'), so helixel-ghostel may only
;; suppress forwarding in states that own buffer edits; insert state
;; must keep it live, or CJK input dies.

(ert-deftest helixel-test-ghostel-forwarding-suppressed-only-off-insert ()
  "Non-insert helixel states suppress forwarding; insert restores it.
Once helixel-ghostel owns the flag (it set it in a non-insert state),
insert state clears it again.  A flag set by an external owner (e.g.
`ghostel-compile') survives insert sync — see the ownership test."
  (with-temp-buffer
    (ghostel-mode)
    (unwind-protect
        (progn
          (helixel-ghostel-mode 1)
          (setq-local helixel--current-state 'normal)
          (helixel-ghostel--sync-forwarding)
          (should ghostel--inhibit-insert-forwarding)
          (setq-local helixel--current-state 'insert)
          (helixel-ghostel--sync-forwarding)
          (should-not (local-variable-p 'ghostel--inhibit-insert-forwarding))
          (setq-local helixel--current-state 'visual)
          (helixel-ghostel--sync-forwarding)
          (should ghostel--inhibit-insert-forwarding)
          (setq-local helixel--current-state 'insert)
          (helixel-ghostel--sync-forwarding)
          (should-not (local-variable-p 'ghostel--inhibit-insert-forwarding)))
      (helixel-ghostel-mode -1))))

(ert-deftest helixel-test-ghostel-forwarding-external-owner-survives-insert ()
  "A non-helixel forwarding barrier is not lifted by insert sync.
`ghostel-compile' sets `ghostel--inhibit-insert-forwarding' itself;
insert state must not clear a flag helixel-ghostel does not own."
  (with-temp-buffer
    (ghostel-mode)
    (unwind-protect
        (progn
          ;; External owner: flag set BEFORE mode entry, never by us.
          (setq-local ghostel--inhibit-insert-forwarding t)
          (helixel-ghostel-mode 1)
          (setq-local helixel--current-state 'insert)
          (helixel-ghostel--sync-forwarding)
          (should (local-variable-p 'ghostel--inhibit-insert-forwarding))
          (should ghostel--inhibit-insert-forwarding))
      (helixel-ghostel-mode -1))))

(ert-deftest helixel-test-ghostel-forwarding-off-clears-read-only ()
  "With forwarding live, a semi-char buffer is not read-only.
Mirrors `ghostel--sync-read-only': live forwarding intercepts foreign
edits, so the read-only barrier would only block IME composition."
  (with-temp-buffer
    (ghostel-mode)
    (unwind-protect
        (let ((ghostel--input-mode 'semi-char)
              (ghostel--term (gensym "fake-term"))
              (ghostel--process nil)
              (ghostel--pty-out-function #'ignore)
              (ghostel--inhibit-insert-forwarding nil))
          ;; A gensym satisfies `ghostel--term' non-nil without entering
          ;; C; `ghostel-alt-screen-p' must be stubbed away from the C
          ;; module (see the guards test above).
          (cl-letf (((symbol-function 'ghostel-alt-screen-p)
                     (lambda () nil)))
          (setq buffer-read-only t)
          (helixel-ghostel-mode 1)
          ;; Mode entry with a non-insert default state suppresses
          ;; forwarding: read-only stays on.
          (unless (eq helixel--current-state 'insert)
            (should ghostel--inhibit-insert-forwarding)
            (should buffer-read-only))
          ;; Switching to insert re-enables forwarding and clears the
          ;; barrier (`ghostel--insert-forwarding-live-p' sees the fake
          ;; writer).
          (unless (eq helixel--current-state 'insert)
            (helixel--switch-state 'insert))
          (should-not (local-variable-p 'ghostel--inhibit-insert-forwarding))
          (should-not buffer-read-only)))
      (helixel-ghostel-mode -1))))

(ert-deftest helixel-test-ghostel-forwarding-off-outside-ghostel-noop ()
  "The sync does nothing outside `ghostel-mode'."
  (with-temp-buffer
    (helixel-ghostel-mode -1)
    (setq-local helixel--current-state 'normal)
    (helixel-ghostel--sync-forwarding)
    (should-not (local-variable-p 'ghostel--inhibit-insert-forwarding))))

(ert-deftest helixel-test-ghostel-passthrough-ignores-idle-input-method ()
  "An active but not composing input method does not claim ctrl keys.
Composition runs synchronously inside `input-method-function' before
any command dispatch, so these commands never run mid-composition
(quail-translating / quail-converting still guard that).  Yielding on
`current-input-method' alone would steal C-r etc. from readline
whenever Chinese mode is on but idle."
  (with-temp-buffer
    (let ((helixel-ghostel-mode t)
          (ghostel--input-mode 'semi-char)
          (ghostel--term (gensym "fake-term"))
          (ghostel--process nil)
          (ghostel--pty-out-function #'ignore)
          (helixel--current-state 'insert)
          (current-input-method "rimel") ; active, idle
          (quail-translating nil)
          (quail-converting nil))
      (should (helixel-ghostel--insert-passthrough-live-p))))
  (with-temp-buffer
    (let ((helixel-ghostel-mode t)
          (ghostel--input-mode 'semi-char)
          (ghostel--term (gensym "fake-term"))
          (ghostel--process nil)
          (ghostel--pty-out-function #'ignore)
          (current-input-method "chinese-py")
          (quail-translating t))
      (should-not (helixel-ghostel--insert-passthrough-live-p))))
  (with-temp-buffer
    (let ((helixel-ghostel-mode t)
          (ghostel--input-mode 'semi-char)
          (ghostel--term (gensym "fake-term"))
          (ghostel--process nil)
          (ghostel--pty-out-function #'ignore)
          (current-input-method "chinese-py")
          (quail-converting t))
      (should-not (helixel-ghostel--insert-passthrough-live-p)))))

;;; Ctrl passthrough vs closer minor-mode bindings (tmux prefix)

(ert-deftest helixel-test-ghostel-ctrl-closer-binding-wins-over-pty ()
  "A closer minor-mode binding is re-dispatched, not sent raw.
`ghostel-tmux-pane-mode' installs the tmux prefix (C-t) in its pane
mode map; the passthrough command must yield to it, otherwise the
prefix key types into the shell instead of opening the tmux map."
  (with-temp-buffer
    (let ((helixel-ghostel-mode t)
          (ghostel--input-mode 'semi-char)
          (ghostel--term (gensym "fake-term"))
          (ghostel--process nil)
          (ghostel--pty-out-function #'ignore)
          (helixel--current-state 'insert)
          (sent nil)
          (ran nil))
      ;; Simulate `ghostel-tmux-pane-mode': a minor map closer than the
      ;; helixel-ghostel mode map binds C-t to a marker command.
      (let ((map (make-sparse-keymap)))
        (define-key map (kbd "C-t") (lambda () (interactive) (setq ran t)))
        (add-minor-mode 'helixel-test-ghostel--fake-pane-mode "" map))
      (setq-local helixel-test-ghostel--fake-pane-mode t)
      (unwind-protect
          (cl-letf (((symbol-function 'ghostel--send-encoded)
                     (lambda (key _mods) (push key sent))))
            (helixel-ghostel--insert-ctrl-passthrough "t")
            (should ran)
            (should (null sent)))
        (setq minor-mode-map-alist
              (assq-delete-all 'helixel-test-ghostel--fake-pane-mode
                               minor-mode-map-alist))))))

(ert-deftest helixel-test-ghostel-ctrl-prefix-map-enters-transient ()
  "C-t passthrough defers to `ghostel-tmux-pane-mode' when present.
The pane prefix resolves to a KEYMAP (a child of
`ghostel-tmux-prefix-map'); the passthrough command enters it via
`set-transient-map', so the NEXT key resolves inside the tmux prefix
map instead of typing into the shell."
  (skip-unless (progn
                 (require 'ghostel-tmux nil t)
                 (and (fboundp 'ghostel-tmux-pane-mode)
                      (boundp 'ghostel-tmux-pane-mode-map)
                      (keymapp (lookup-key ghostel-tmux-pane-mode-map
                                           (kbd "C-t"))))))
  (with-temp-buffer
    (let ((helixel-ghostel-mode t)
          (ghostel--input-mode 'semi-char)
          (ghostel--term (gensym "fake-term"))
          (ghostel--process nil)
          (ghostel--pty-out-function #'ignore)
          (helixel--current-state 'insert)
          (sent nil))
      (ghostel-tmux-pane-mode 1)
      (unwind-protect
          (cl-letf (((symbol-function 'ghostel--send-encoded)
                     (lambda (key _mods) (push key sent))))
            (helixel-ghostel--insert-ctrl-passthrough "t")
            ;; No raw ctrl key was encoded to the PTY; the transient
            ;; prefix map is active and holds the tmux commands.
            (should (null sent))
            (should overriding-terminal-local-map)
            (should (commandp (lookup-key overriding-terminal-local-map
                                          (kbd "s")))))
        (ghostel-tmux-pane-mode -1)
        (setq overriding-terminal-local-map nil)))))

(ert-deftest helixel-test-ghostel-ctrl-no-closer-binding-still-raw ()
  "Without a closer binding, ctrl passthrough still sends the raw key.
readline keys (C-k, C-w, C-r...) must keep reaching the shell."
  (with-temp-buffer
    (let ((helixel-ghostel-mode t)
          (ghostel--input-mode 'semi-char)
          (ghostel--term (gensym "fake-term"))
          (ghostel--process nil)
          (ghostel--pty-out-function #'ignore)
          (helixel--current-state 'insert)
          (sent nil))
      (cl-letf (((symbol-function 'ghostel--send-encoded)
                 (lambda (key _mods) (push key sent))))
        (helixel-ghostel--insert-ctrl-passthrough "k"))
      (should (equal '("k") sent)))))

(ert-deftest helixel-test-ghostel-p-point-follows-paste-end ()
  "After `p', Emacs point sits after the pasted text.
Regression: the restore read the echo after a single-burst drain and
the reported cursor was INSIDE the pasted text (point landed at
\"helixel-sh|ims.elc\").  The drain now runs a fixed window and the
simulated echo always reports the final cell."
  (helixel-test-ghostel--with-paste
   (lambda ()
     (goto-char 3)
     (let ((this-command 'helixel-ghostel-yank))
       (call-interactively #'helixel-ghostel-yank))
     ;; "XX" pasted at the cursor cell 3: the shell inserts there —
     ;; the cursor ends at 5 and Emacs point follows it, never inside
     ;; the pasted text.
     (should (= (point) 5))
     (should (= ghostel--cursor-char-pos 5)))))

(ert-deftest helixel-test-ghostel-p-no-right-arrow-accepts-suggestion ()
  "`p' sends NO right arrow: a trailing suggestion is not accepted.
zsh-autosuggestions binds forward-char to ACCEPT at the input end —
an anchor of cursor+1 sent one right arrow before the paste, and
the grey suggestion was taken first, then the paste followed.  The
shell inserts at its cursor cell, so the paste needs no cursor move
at all."
  (helixel-test-ghostel--with-paste
   (lambda ()
     ;; Cursor at the typed-input end (3) with a suggestion visible —
     ;; the exact zsh-autosuggestions situation.
     (setq helixel-test-ghostel--pty-cursor 3
           ghostel--cursor-char-pos 3)
     (goto-char 3)
     (let ((this-command 'helixel-ghostel-yank))
       (call-interactively #'helixel-ghostel-yank))
     (should (equal helixel-test-ghostel--pasted '("XX")))
     (should (= (helixel-test-ghostel--pty-rights) 0))
     (should (= (helixel-test-ghostel--pty-lefts) 0))))
  (helixel-test-ghostel--with-paste
   (lambda ()
     ;; Same for `P'.
     (setq helixel-test-ghostel--pty-cursor 3
           ghostel--cursor-char-pos 3)
     (goto-char 3)
     (let ((this-command 'helixel-ghostel-yank-before))
       (call-interactively #'helixel-ghostel-yank-before))
     (should (= (helixel-test-ghostel--pty-rights) 0)))))

;;; Word-boundary syntax table

(ert-deftest helixel-test-ghostel-syntax-table-installed ()
  "Mode on installs the boundary table; off restores the saved one."
  (with-temp-buffer
    (ghostel-mode)
    (unwind-protect
        (let ((original (syntax-table)))
          (helixel-ghostel-mode 1)
          (should (eq (syntax-table) helixel-ghostel-syntax-table))
          (should helixel-ghostel--saved-syntax-table)
          ;; Path components terminate words: "/" is punctuation.
          (should (eq (char-syntax ?/) ?.))
          (should (eq (char-syntax ?w) ?w))
          (helixel-ghostel-mode -1)
          (should (eq (syntax-table) original)))
      (helixel-ghostel-mode -1))))

;;; Vanilla-first motion (selection semantics)

(defvar helixel-test-ghostel--last-synced nil
  "Position last synced by the stubbed `goto-input-position'.")

(defun helixel-test-ghostel--with-motion-setup (body-fn)
  "Run BODY-FN with full helixel state + a stubbed PTY cursor transport.
Loads helixel, enters normal state in a normal-mode buffer (so vanilla
`w' motion bookkeeping runs), and stubs
`helixel-ghostel-goto-input-position' to record the sync target in
`helixel-test-ghostel--last-synced' while keeping `point' where the
vanilla motion put it."
  (require 'helixel)
  ;; Batch mode defaults `transient-mark-mode' to nil, which makes
  ;; `use-region-p' always nil — the interactive default is t.
  (setq transient-mark-mode t)
  (with-temp-buffer
    (let ((helixel-ghostel-mode t)
          (ghostel--input-mode 'semi-char)
          (ghostel--term nil)
          (ghostel--process nil)
          (ghostel--term-rows 5)
          (ghostel--cursor-pos '(7 . 0))
          (helixel-test-ghostel--last-synced nil)
          (inhibit-read-only t))
      (insert "$ foo bar baz")
      (let ((ghostel--cursor-char-pos (point-min)))
        (put-text-property (point-min) (point-max) 'ghostel-input t)
        (setq-local helixel--current-state 'normal)
        (helixel-normal-state 1)
        (goto-char (point-min))
        ;; Make the PTY path active without a real process/terminal:
        ;; stub the live guard so `--prompt-active-p' is t.
        (cl-letf (((symbol-function 'helixel-ghostel--terminal-live-p)
                   (lambda () t))
                  ((symbol-function 'helixel-ghostel-goto-input-position)
                   (lambda (pos)
                     (setq helixel-test-ghostel--last-synced pos)
                     (goto-char pos)
                     t)))
          (funcall body-fn))))))

(defvar helixel-test-ghostel--backspaces nil
  "Backspace count recorded by the `--with-pty-word' stub.")

(defun helixel-test-ghostel--with-pty-word (body-fn)
  "Run BODY-FN with a live shell cursor that Alt-f advances.
`ghostel--cursor-char-pos' starts at the prompt end (after the dollar
space prompt, pos 3) and the stubbed `ghostel--send-encoded' for Alt-f
moves it to pos 7 (the next word start).  Backspace records the delete
so `d' after `w' is observable.  The shell owns the word boundary,
exactly like a real prompt."
  (setq transient-mark-mode t)
  (with-temp-buffer
    (let ((helixel-ghostel-mode t)
          (ghostel--input-mode 'semi-char)
          (ghostel--term nil)
          (ghostel--process nil)
          (ghostel--term-rows 5)
          (ghostel--cursor-pos '(7 . 0))
          (cursor 3)
          (helixel-test-ghostel--backspaces 0)
          (inhibit-read-only t))
      (insert "$ foo bar baz")
      (let ((ghostel--cursor-char-pos cursor))
        (put-text-property (point-min) (point-max) 'ghostel-input t)
        (setq-local helixel--current-state 'normal)
        (helixel-normal-state 1)
        (goto-char cursor)
        (cl-letf (((symbol-function 'helixel-ghostel--terminal-live-p)
                   (lambda () t))
                  ((symbol-function 'helixel-ghostel--sync-render)
                   (lambda ()))
                  ((symbol-function 'helixel-ghostel--reset-cursor-point)
                   (lambda () (goto-char cursor)))
                  ((symbol-function 'ghostel--send-encoded)
                   (lambda (key mods)
                     (cond
                      ((and (equal key "f") (equal mods "alt"))
                       (setq cursor 7)
                       (setq ghostel--cursor-char-pos 7))
                      ((equal key "backspace")
                       (cl-incf helixel-test-ghostel--backspaces))))))
          (funcall body-fn))))))

(ert-deftest helixel-test-ghostel-word-motion-creates-selection ()
  "`helixel-ghostel-word-forward' selects the shell's word span.
The shell cursor moves 3 -> 7 (Alt-f); the movement selection spans
[3, 7], mark at the old cursor and point at the new one."
  (helixel-test-ghostel--with-pty-word
   (lambda ()
     (helixel-ghostel-word-forward)
     (should mark-active)
     (should (= (mark t) 3))
     (should (= (point) 7))
     (should (and helixel--pending-sel
                  (eq (helixel-sel-kind helixel--pending-sel)
                      'helixel-movement-sel))))))

(ert-deftest helixel-test-ghostel-word-motion-syncs-cursor ()
  "After `w', point follows the shell cursor to the new word."
  (helixel-test-ghostel--with-pty-word
   (lambda ()
     (helixel-ghostel-word-forward)
     (should (= (point) 7)))))

(ert-deftest helixel-test-ghostel-word-motion-d-then-deletes-word ()
  "`w' followed by `d' deletes the selected span over the PTY.
The selection [3,7] is deleted with 4 backspaces (one per character)."
  (helixel-test-ghostel--with-pty-word
   (lambda ()
     (helixel-ghostel-word-forward)
     (let ((this-command 'helixel-ghostel-kill))
       (call-interactively #'helixel-ghostel-kill))
     (should (= helixel-test-ghostel--backspaces 4)))))

(ert-deftest helixel-test-ghostel-char-motion-extends-visual ()
  "`l' extends an active visual selection (vanilla transparent)."
  (helixel-test-ghostel--with-motion-setup
   (lambda ()
     ;; Enter visual with a selection from pos 1.
     (push-mark (point-min) t t)
     (setq-local helixel--current-state 'visual)
     (let ((before-end (region-end)))
       (helixel-ghostel-forward-char)
       (should (use-region-p))
       (should (> (region-end) before-end))))))

(ert-deftest helixel-test-ghostel-word-motion-clamps-point-to-input ()
  "A rightward `w' past the input end clamps point to the input end."
  (helixel-test-ghostel--with-motion-setup
   (lambda ()
     ;; The buffer's last word "baz" ends at point-max; simulate a
     ;; renderer padding tail so input-end sits before it.
     (let ((input-end (point-max)))
       (insert "   ")
       (goto-char input-end)
       ;; Move back one word, then forward past input end.
       (helixel-ghostel-word-backward)
       (helixel-ghostel-word-forward)
       (should (<= (point) input-end))))))

(ert-deftest helixel-test-ghostel-vanilla-motion-fallback-off-prompt ()
  "Off the prompt, `--vanilla-motion' degrades to the fallback path."
  (with-temp-buffer
    (let ((helixel-ghostel-mode nil)
          (inhibit-read-only t)
          (ran nil))
      (insert "foo bar")
      (goto-char (point-min))
      (cl-letf (((symbol-function 'helixel-forward-word-start)
                 (lambda () (interactive) (setq ran t))))
        (helixel-ghostel--vanilla-motion #'helixel-forward-word-start))
      (should ran))))

(ert-deftest helixel-test-ghostel-wd-after-redraw-clears-region ()
  "`w' then `d' deletes the span even after a redraw cleared it.
Ghostel redraws clear selections covering repainted rows (the shell
echoes between the motion and the operator).  The mark MARKER survives
and the movement `helixel--pending-sel' is still pending, so the
operator rebuilds the range from the mark instead of deleting one
character."
  (helixel-test-ghostel--with-pty-word
   (lambda ()
     (helixel-ghostel-word-forward)
     (should (use-region-p))
     (should (= (mark t) 3))
     ;; Simulate the ghostel redraw clearing the region: the selection
     ;; is gone but the mark marker and pending-sel survive.
     (deactivate-mark)
     (should-not (use-region-p))
     (should (= (mark t) 3))
     ;; The rebuilt range comes from the surviving mark (3) and point (7).
     (should (equal (helixel-ghostel--maybe-visual-range) '(3 7 char)))
     (let ((this-command 'helixel-ghostel-kill))
       (call-interactively #'helixel-ghostel-kill))
     (should (= helixel-test-ghostel--backspaces 4)))))

(ert-deftest helixel-test-ghostel-uncovered-edits-noop-on-live-grid ()
  "Uncovered editing commands become no-ops on a live ghostel grid.
Regression: `C' (change-noyank), `r' (replace), `y' (kill-ring-save)
and friends ran vanilla buffer edits and hit the read-only grid.  They
now degrade through `helixel-ghostel--fallback-edit', which skips the
operator when a live terminal owns the buffer."
  (with-temp-buffer
    (let ((inhibit-read-only t)
          (ran nil))
      (insert "foo bar")
      (ghostel-mode)
      (setq-local helixel-ghostel-mode t)
      (setq-local helixel--current-state 'normal)
      (setq-local ghostel--term t)
      (goto-char (point-min))
      (cl-letf (((symbol-function 'helixel-change-noyank)
                 (lambda () (interactive) (setq ran t)))
                ((symbol-function 'helixel-replace)
                 (lambda () (interactive) (setq ran t)))
                ((symbol-function 'helixel-kill-ring-save)
                 (lambda () (interactive) (setq ran t)))
                ((symbol-function 'helixel-indent-left)
                 (lambda () (interactive) (setq ran t))))
        (helixel-ghostel-change-noyank)
        (helixel-ghostel-replace)
        (helixel-ghostel-kill-ring-save)
        (helixel-ghostel-indent-left)
        (should (null ran))))))

(ert-deftest helixel-test-ghostel-kill-stores-kill-ring ()
  "`d' stores the deleted text so `p' can paste it back.
Regression: the PTY kill path deleted the span but never pushed it to
the kill ring, so `p' had nothing to paste."
  (let ((kill-ring (list "sentinel"))
        (kill-ring-yank-pointer kill-ring))
    (helixel-test-ghostel--with-pty-word
     (lambda ()
       (let ((before (current-kill 0)))
         (helixel-ghostel-word-forward)
         (let ((this-command 'helixel-ghostel-kill))
           (call-interactively #'helixel-ghostel-kill))
         ;; The deleted span [3,7] = "foo " landed at the kill-ring head.
         (should (string= (substring-no-properties (current-kill 0))
                          "foo "))
         (should (not (equal (current-kill 0) before))))))))

(ert-deftest helixel-test-ghostel-delete-black-hole-skips-kill-ring ()
  "`D' deletes without touching the kill ring (Helix black-hole)."
  (let ((kill-ring (list "sentinel"))
        (kill-ring-yank-pointer kill-ring))
    (helixel-test-ghostel--with-pty-word
     (lambda ()
       (let ((before (current-kill 0)))
         (helixel-ghostel-word-forward)
         (let ((this-command 'helixel-ghostel-delete))
           (call-interactively #'helixel-ghostel-delete))
         (should (string= (current-kill 0) before))
         (should (= helixel-test-ghostel--backspaces 4)))))))

(ert-deftest helixel-test-ghostel-goto-tracks-cursor ()
  "`goto-input-position' updates `ghostel--cursor-char-pos' after moving.
tmux control mode reports no pure cursor moves, so Emacs must track the
shell cursor itself; otherwise the next motion computes its delta from
a stale position and drives the cursor wrong."
  (with-temp-buffer
    (let ((helixel-ghostel-mode t)
          (ghostel--input-mode 'semi-char)
          (ghostel--term (gensym "term"))
          (ghostel--process nil)
          (ghostel--term-rows 5)
          (ghostel--cursor-pos '(0 . 0))
          (ghostel--cursor-char-pos 5)
          (ghostel--viewport-start (point-min))
          (sent nil)
          (inhibit-read-only t))
      (insert "hello world")
      (put-text-property (point-min) (point-max) 'ghostel-input t)
      ;; Stub the senders so no real PTY bytes escape; the function
      ;; under test records the keys it would send.
      (cl-letf (((symbol-function 'ghostel--send-encoded)
                 (lambda (key _mods) (push key sent)))
                ((symbol-function 'helixel-ghostel--sync-render)
                 (lambda ())))
        ;; Move right from col 4 (pos 5) to col 10 (pos 11).
        (helixel-ghostel-goto-input-position 11)
        (should (= ghostel--cursor-char-pos 11))
        (should (member "right" sent))))))

(ert-deftest helixel-test-ghostel-motion-works-on-readonly-grid ()
  "Motions keep working on a live ghostel grid (read-only, alt-screen).
Regression: the earlier read-only guard in `helixel-ghostel--fallback'
also blocked motions in TUI buffers, so `w'/`b'/`e' froze.  The guard
now lives only in `helixel-ghostel--fallback-edit'."
  (with-temp-buffer
    (let ((inhibit-read-only t))
      (insert "foo bar baz")
      ;; A ghostel-mode buffer with a live terminal: the grid is
      ;; read-only (buffer-read-only t) but motions must still run.
      (ghostel-mode)
      (setq buffer-read-only t)
      (setq-local helixel-ghostel-mode t)
      (setq-local helixel--current-state 'normal)
      (goto-char (point-min))
      (unwind-protect
          (progn
            (call-interactively #'helixel-forward-word-start)
            (should (= (point) 5))
            ;; b moves back.
            (call-interactively #'helixel-backward-word-start)
            (should (= (point) 1))
            ;; e moves to word end.
            (call-interactively #'helixel-forward-word-end)
            (should (= (point) 4)))
        (setq buffer-read-only nil)))))

(ert-deftest helixel-test-ghostel-edit-guard-blocks-on-live-terminal ()
  "Editing commands become no-ops on a live ghostel terminal.
`helixel-ghostel--fallback-edit' skips the vanilla operator in a
ghostel-mode buffer with a live `ghostel--term' (the read-only TUI
grid), while `helixel-ghostel--fallback' (motions) is not blocked."
  (with-temp-buffer
    (let ((inhibit-read-only t)
          (ran nil))
      (insert "foo bar")
      ;; Simulate the live TUI grid: ghostel-mode + non-nil term.
      (ghostel-mode)
      (setq-local helixel-ghostel-mode t)
      (setq-local helixel--current-state 'normal)
      (setq-local ghostel--term t)
      (goto-char (point-min))
      (cl-letf (((symbol-function 'helixel-kill)
                 (lambda () (interactive) (setq ran t))))
        ;; Live terminal: the operator is skipped.
        (helixel-ghostel--fallback-edit #'helixel-kill)
        (should (null ran))
        ;; Dead terminal: the operator runs.
        (setq-local ghostel--term nil)
        (helixel-ghostel--fallback-edit #'helixel-kill)
        (should ran)))))

(ert-deftest helixel-test-ghostel-kill-from-scrollback-snaps-to-input-row ()
  "PTY editing from scrollback returns point to the live input row.
Paging with C-v/M-v moves point into the rendered scrollback; `d',
`c' and `p' must target the live input instead of clamping against
read-only scrollback positions or sending stray keys."
  (setq transient-mark-mode t)
  (with-temp-buffer
    (let ((helixel-ghostel-mode t)
          (ghostel--input-mode 'semi-char)
          (ghostel--term t)
          (ghostel--process nil)
          (ghostel--pty-out-function (lambda (&rest _) nil))
          (ghostel--term-rows 3)
          (ghostel--cursor-char-pos nil)
          (ghostel--viewport-start nil)
          (sent nil)
          (inhibit-read-only t))
      (insert "old one\nold two\n$ foo bar baz")
      (setq ghostel--cursor-char-pos (point-max))
      (setq ghostel--cursor-pos
            (cons (save-excursion
                    (goto-char (point-max))
                    (current-column))
                  2))
      (cl-letf (((symbol-function 'ghostel-alt-screen-p)
                 (lambda () nil))
                ((symbol-function 'ghostel--send-encoded)
                 (lambda (key mods) (push (cons key mods) sent)))
                ((symbol-function 'helixel-ghostel--sync-render)
                 (lambda () nil)))
        (goto-char (point-min))
        (push-mark (line-end-position) t t)
        (should (use-region-p))
        (should-not (ghostel-point-on-cursor-row-p))
        (let ((this-command 'helixel-ghostel-kill))
          (call-interactively #'helixel-ghostel-kill))
        (should (= (point) (point-max)))
        (should-not (use-region-p))
        (should (null sent))))))

(ert-deftest helixel-test-ghostel-redraw-preserves-selection-and-markers ()
  "A ghostel redraw restores the active region and action-ring markers.
The live target buffer may not be current when `ghostel--redraw-now'
runs; redraw also deactivates a repainted region and can collapse
markers inside rewritten rows.  The advice must sample and restore in
the target buffer and preserve point/mark orientation plus action
markers used by `;' cycling."
  (setq transient-mark-mode t)
  (let ((target (generate-new-buffer " *hg-redraw-target*"))
        (other (generate-new-buffer " *hg-redraw-other*")))
    (unwind-protect
        (with-current-buffer target
          (let ((inhibit-read-only t)
                (helixel-ghostel-mode t)
                (ghostel--input-mode 'semi-char)
                (ghostel--pending-redraw t)
                (helixel--current-state 'normal)
                (helixel--pending-sel nil))
            (insert "sh-3.2$ foo bar foobar")
            (goto-char 13)
            (push-mark 23 t t)
            (let* ((mr (cons (copy-marker 13)
                             (copy-marker 23 t)))
                   (sp (copy-marker 23))
                   (action (make-helixel-action
                            :mark-region mr
                            :start-point sp)))
              (setq-local helixel--live-action action
                          helixel-last-action nil
                          helixel--action-ring nil)
              (with-current-buffer other
                (cl-letf (((symbol-function 'ghostel-alt-screen-p)
                           (lambda () nil)))
                  (helixel-ghostel--around-redraw
                   (lambda (_buf _force)
                     (with-current-buffer target
                       (setq ghostel--pending-redraw nil)
                       (deactivate-mark)
                       (set-marker (car mr) 1)
                       (set-marker (cdr mr) 1)
                       (set-marker sp 1)
                       nil))
                   target nil)))
              (with-current-buffer target
                (should mark-active)
                (should (use-region-p))
                (should (= (point) 13))
                (should (= (mark t) 23))
                (should (= (marker-position (car mr)) 13))
                (should (= (marker-position (cdr mr)) 23))
                (should (= (marker-position sp) 23))))))
      (kill-buffer target)
      (kill-buffer other))))

(ert-deftest helixel-test-ghostel-trim-action-mark-region ()
  "Trailing renderer padding is trimmed from the live action mark-region.
Ghostel pads prompt rows with spaces up to a right prompt; a word
motion's mark-region must not extend into that padding, otherwise `;'
group span selection and a following delete cover unselected input."
  (with-temp-buffer
    (insert "prompt foo bar foobar" (make-string 40 ?\s) "git:master*")
    (let* ((beg (save-excursion
                  (goto-char (point-min))
                  (search-forward "bar ")
                  (match-beginning 0)))
           (foobar-end (save-excursion
                         (goto-char (point-min))
                         (search-forward "foobar")
                         (match-end 0)))
           (end (save-excursion
                  (goto-char (point-min))
                  (search-forward "git:master*")
                  (match-beginning 0)))
           (mr (cons (copy-marker beg)
                     (copy-marker end t)))
           (action (make-helixel-action :mark-region mr)))
      (setq-local helixel--live-action action)
      (helixel-ghostel--trim-action-mark-region)
      (should (= (marker-position (car mr)) beg))
      (should (= (marker-position (cdr mr)) foobar-end)))))

(provide 'helixel-test-ghostel)
;;; helixel-test-ghostel.el ends here
