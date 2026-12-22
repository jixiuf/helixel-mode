;;; helixel-ghostel.el --- Ghostel terminal integration for helixel-mode  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  jixiuf

;; Author: jixiuf <https://github.com/jixiuf>
;; Keywords: terminals
;; SPDX-License-Identifier: GPL-3.0-or-later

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

;; Helixel-mode integration for the ghostel terminal emulator, modeled on
;; `evil-ghostel'.
;;
;; Like the evil variant, the surface area is tiny.  Basic motions (h l w b e)
;; stay vanilla helixel, so point roams freely over the rendered rows.  Only
;; the commands that drive the shell's line editor are customized: operators
;; (d c r p P and the backward-delete variants) clamp their range to
;; [input-start, input-end] and apply it over the PTY (arrows, backspaces,
;; bracketed paste); i a I A drive the shell cursor to point; ^ jumps past
;; the prompt; j never moves past the live prompt row; u sends readline undo.
;;
;; Outside a live prompt (alt-screen TUIs, `ghostel-copy-mode',
;; `ghostel-emacs-mode', `ghostel-line-mode') every command falls through
;; to the helixel original via remap-aware dispatch.
;;
;; ESC routing: in insert state, ESC goes to the terminal while an alt-screen
;; app runs (vim, less, Claude Code) and exits to helixel normal state
;; otherwise.  `C-c C-r' (`helixel-ghostel-toggle-send-escape') changes the
;; routing per buffer; the `helixel-ghostel-escape' option sets the default.
;;
;; Enable by adding to your init:
;;
;;   (use-package helixel-ghostel
;;     :after (ghostel helixel)
;;     :hook (ghostel-mode . helixel-ghostel-mode))

;;; Code:

(require 'helixel-keymap)
(require 'ghostel)

(declare-function ghostel--alt-screen-p "ghostel-module")
(declare-function ghostel--sync-read-only "ghostel")
(declare-function ghostel--suggestion-p "ghostel-line-mode" (beg end ref))
(defvar ghostel--pty-out-function nil
  "Ghostel's alternative PTY writer (tmux integration).")
(defvar ghostel-tmux--controller-buffer nil
  "Buffer of the ghostel-tmux controller, set in pane buffers.")
(defvar ghostel-tmux--controller-process nil
  "The tmux -C subprocess, buffer-local in the controller buffer.")

(defvar helixel-ghostel-mode)


;; Customization

(defgroup helixel-ghostel nil
  "Helixel-mode integration for ghostel."
  :group 'ghostel
  :prefix "helixel-ghostel-")

(defcustom helixel-ghostel-escape 'auto
  "Where insert-state ESC is routed in ghostel buffers.

`auto'     - to the terminal in alt-screen mode (vim, less, htop, …);
             otherwise helixel's binding exits to normal state.
`terminal' - always send ESC to the terminal.
`helixel'  - always run helixel's exit-to-normal binding.

Sets the initial value of the buffer-local routing mode; change it per
buffer with \\[helixel-ghostel-toggle-send-escape]."
  :type '(choice (const :tag "Auto (alt-screen heuristic)" auto)
                 (const :tag "Always to terminal" terminal)
                 (const :tag "Always to helixel" helixel)))

(defcustom helixel-ghostel-sync-render-max-iterations 10
  "Iteration cap for waiting on terminal output to settle.
Each iteration waits up to 50 ms, bounding the total wait at ~500 ms."
  :type 'integer)

(defcustom helixel-ghostel-word-boundaries "!\"#$%&'()*+,-./:;<=>?@[\\]^`{|}~"
  "Characters that terminate words for helixel motions in ghostel buffers.

The default matches Vim's iskeyword: letters, digits, and underscore are word
constituents, so `w', `b', `e', and `miw' stop at path components (`bar' in
`~/src/foo/bar.txt') instead of spanning the whole path.

The table drives every syntax-based word command, not only helixel's: while
`helixel-ghostel-mode' is on, double-click, dabbrev, and line-mode `M-f'
likewise see path components, not the whole path.

nil keeps ghostel's path-aware `ghostel-mode-syntax-table'.  While a
string is installed it takes precedence for printable ASCII, so
`ghostel-word-boundary-string' only governs non-ASCII characters.

The option is global (buffer-local values are ignored) and realized into
`helixel-ghostel-syntax-table'; use `setopt' or `customize-set-variable'
so live buffers pick up the change."
  :type '(choice (const :tag "Keep ghostel's path-aware boundaries" nil)
                 (string :tag "Boundary characters"))
  :initialize #'custom-initialize-default
  :set (lambda (sym newval)
         (set-default-toplevel-value sym newval)
         (dolist (buf (buffer-list))
           (when (buffer-local-value 'helixel-ghostel-mode buf)
             (with-current-buffer buf
               (helixel-ghostel--restore-word-boundaries)
               (helixel-ghostel--install-word-boundaries))))))

(defvar helixel-ghostel-syntax-table
  (let ((table (make-syntax-table ghostel-mode-syntax-table)))
    (ghostel--realize-word-boundaries
     table helixel-ghostel-word-boundaries)
    table)
  "Syntax table installed in ghostel buffers while `helixel-ghostel-mode' is on.
Realized from `helixel-ghostel-word-boundaries' for printable ASCII;
non-ASCII characters inherit from `ghostel-mode-syntax-table'.

Note: the defcustom `:set' re-realizes the table in place (the object
identity stays stable), so the reference captured here survives Customize
changes.")

;; Apply the default initial helixel state for ghostel buffers: keep the
;; existing `helixel-major-mode-default-states' entry in sync with the
;; option (nil leaves the user's configuration untouched).
(defcustom helixel-ghostel-initial-state 'insert
  "Initial helixel state for new `ghostel-mode' buffers.
Mirrored into `helixel-major-mode-default-states' for `ghostel-mode';
setting via Customize, `setopt', or `customize-set-variable' applies the
change immediately."
  :type '(choice (const :tag "Insert" insert)
                 (const :tag "Normal" normal)
                 (const :tag "Motion" motion)
                 (symbol :tag "Other state"))
  :set (lambda (sym val)
         (set-default-toplevel-value sym val)
         (setq helixel-major-mode-default-states
               (cons (cons 'ghostel-mode val)
                     (assq-delete-all 'ghostel-mode
                                      helixel-major-mode-default-states)))))


;; Guard predicates

(defun helixel-ghostel--prompt-active-p ()
  "Return non-nil when helixel-ghostel drives the shell's line editor.
`helixel-ghostel--terminal-live-p' on the main screen (not an alt-screen
TUI): the state in which `helixel-ghostel-*' commands route keys to the
PTY instead of running helixel originals.

The tmux integration (`ghostel--pty-out-function' set) reports no
reliable alt-screen state — ghostel-tmux never tracks it and the C
renderer can leave it stuck true after a TUI exits.  For bridged
terminals the alt-screen check is skipped entirely, so a plain prompt
keeps routing; a real TUI inside tmux still passes keys through the
normal insert-state path."
  (and (helixel-ghostel--terminal-live-p)
       (or (and ghostel--pty-out-function t)
           (not (ghostel-alt-screen-p)))))

(defun helixel-ghostel--terminal-live-p ()
  "Return non-nil while a live semi-char terminal can receive keys.
Gates raw passthrough keys (Ctrl, Delete) a TUI still wants.

A ghostel buffer writes to the PTY through either a live subprocess
`ghostel--process', or an alternative writer
`ghostel--pty-out-function' (used by the tmux integration).  The
latter leaves `ghostel--process' nil, so both must be checked, using
the same two-writer form as `ghostel--insert-forwarding-live-p'."
  (and helixel-ghostel-mode
       ghostel--term
       (or ghostel--pty-out-function
           (and ghostel--process (process-live-p ghostel--process)))
       (eq ghostel--input-mode 'semi-char)))

(defun helixel-ghostel--line-mode-active-p ()
  "Return non-nil when ghostel line mode editing is in effect.
Then shell input is plain buffer text between `ghostel--line-input-start'
and `ghostel--line-input-end', so helixel's operators apply directly."
  (and helixel-ghostel-mode
       (eq ghostel--input-mode 'line)
       (markerp ghostel--line-input-start)
       (markerp ghostel--line-input-end)))

(defun helixel-ghostel--editing-p ()
  "Return non-nil when a helixel-ghostel command should route over the PTY.
True on a live prompt (`helixel-ghostel--prompt-active-p') or in ghostel
line mode (`helixel-ghostel--line-mode-active-p').  Alt-screen TUIs and
ghostel copy/emacs modes are NOT editing states: operators fall through
to the helixel originals there."
  (or (helixel-ghostel--prompt-active-p)
      (helixel-ghostel--line-mode-active-p)))

(defun helixel-ghostel--fallback (cmd)
  "Run helixel command CMD in its original (non-PTY) form.
Outside a live prompt the remapped helixel-ghostel command degrades to
the helixel original with the current prefix argument.  Motions keep
working: a read-only rendered grid only blocks edits, not point."
  (let ((current-prefix-arg current-prefix-arg))
    (call-interactively cmd)))

(defun helixel-ghostel--fallback-edit (cmd)
  "Run editing command CMD in its original form, guarded for PTY grids.
Like `helixel-ghostel--fallback', but skipped in a ghostel buffer whose
terminal is live: the rendered buffer is read-only there, and an
editing command in an alt-screen TUI (vim, tmux, less, ...) should
never touch the buffer — the operator becomes a no-op on the read-only
grid while helixel keeps its bindings."
  (unless (and (derived-mode-p 'ghostel-mode)
               ghostel--term)
    (helixel-ghostel--fallback cmd)))


;; Input region: boundaries on the cursor row.  ghostel core provides the
;; prompt boundary (`ghostel-input-start-point'); we add the right edge.

(defun helixel-ghostel--suggestion-p (cursor region-end)
  "Non-nil when [CURSOR, REGION-END) looks like an autosuggestion.
That is a single greyed-out color run to the region end, past typed input;
see `ghostel--suggestion-p'."
  (and (helixel-ghostel--input-start)       ; typed input precedes the cursor
       (< cursor region-end)                ; a trailing run exists
       (ghostel--suggestion-p cursor region-end (1- cursor))))

(defun helixel-ghostel--trim-styled-suffix (cursor)
  "Drop a face-styled suffix past CURSOR from point; leave point there.
Without OSC 133 tagging the row carries no `ghostel-input' region, so
the padding strip keeps the right-aligned prompt the shell draws past
the live cursor.  A styled run beyond CURSOR that only whitespace
separates from it — the `input␣␣␣RPROMPT' shape — is decoration, not
typed input.  Styled text touching the cursor stays: it may be
syntax-highlighted typed input.  Expected to run with point at the
padding-stripped end of the row (see `helixel-ghostel--input-end')."
  (let ((pos (point)))
    (while (and (> pos cursor)
                (get-text-property (1- pos) 'face))
      (setq pos (1- pos)))
    (when (and (> pos cursor)
               (save-excursion
                 (goto-char cursor)
                 (skip-chars-forward " \t" pos)
                 (eq (point) pos)))
      (goto-char pos)
      (skip-chars-backward " \t" cursor))
    (point)))

(defun helixel-ghostel--input-end ()
  "Return the position just after typed input on the cursor row, or nil.
Prefers the first `ghostel-input' region (OSC 133), else end-of-line
minus padding; a trailing autosuggestion is excluded (boundary at the
cursor), and so is a styled right-aligned prompt without tagging."
  (when ghostel--cursor-char-pos
    (save-excursion
      (goto-char ghostel--cursor-char-pos)
      (let* ((bol (line-beginning-position))
             (eol (line-end-position))
             (region-start (text-property-any bol eol 'ghostel-input t))
             (region-end (and region-start
                              (next-single-property-change
                               region-start 'ghostel-input nil eol)))
             (cursor ghostel--cursor-char-pos))
        (cond
         ((and region-end (< cursor region-end)
               (helixel-ghostel--suggestion-p cursor region-end))
          cursor)
         (region-end)
         ;; No `ghostel-input' region: strip renderer padding back from
         ;; EOL, but never past the live cursor — on an empty prompt that
         ;; would strip the prompt's trailing space and land A / $ / the
         ;; operator clamp inside the prompt.
         (t (goto-char eol)
            (skip-chars-backward " \t" bol)
            (helixel-ghostel--trim-styled-suffix cursor)
            (max (point) cursor)))))))

(defun helixel-ghostel--input-start ()
  "Return the prompt boundary on the cursor row, or nil if undetected.
Unlike `ghostel-input-start-point', returns nil (not the cursor) when no
prompt is recognized, so an operator's BEG stays unclamped rather than
collapsing the range — the behavior for shells without prompt tracking."
  (let ((s (ghostel-input-start-point)))
    (and s ghostel--cursor-char-pos (< s ghostel--cursor-char-pos) s)))

(defun helixel-ghostel--cursor-left-limit ()
  "Return the input start the terminal cursor cannot move left of, or nil.
A prompt ending at the cursor counts when the regexp corroborates the
prompt run: `ghostel--regex-prompt-end' can overrun the cursor into
padding on an empty prompt, so its end is clamped before the check.
The check itself guards a shell that sends OSC 133 A without B, which
marks typed text as prompt — the regexp must reach at least the
property-detected prompt start."
  (when-let* ((cursor ghostel--cursor-char-pos)
              (start (ghostel--cursor-row-input-start))
              ((or (< start cursor)
                   (let ((end (ghostel--regex-prompt-end cursor)))
                     (and end (>= (min end cursor) start))))))
    start))

(defun helixel-ghostel--clamp (beg end)
  "Clamp BEG..END to the editable input region; return a (BEG . END) cons.
BEG is raised to `helixel-ghostel--input-start', END lowered to
`helixel-ghostel--input-end', so motion overshoot (e.g. `d' on the last
word) can't over-delete past the live input.  END is never below BEG."
  (let* ((start (helixel-ghostel--input-start))
         (input-end (helixel-ghostel--input-end))
         (beg (or beg (point)))
         (end (or end beg))
         (b (if start (max beg start) beg))
         (e (if input-end (min end input-end) end)))
    (cons b (max b e))))

(defun helixel-ghostel--clamp-to-input-range (beg end)
  "Clamp a selection BEG..END to the typed input, per endpoint.
An endpoint on the terminal cursor's row is raised to the prompt
boundary (`helixel-ghostel--cursor-left-limit') and lowered to the
typed-input end (`helixel-ghostel--input-end'), so the prompt prefix,
renderer padding, a right prompt, and an autosuggestion never join the
range.  Endpoints on other rows — scrollback above the prompt — stay
whole, unlike `helixel-ghostel--clamp' which collapses everything into
the cursor row's editable bounds.  Off a live prompt, or without a
reported cursor, BEG and END return unchanged.  Returns (BEG . END);
the range never inverts."
  (let ((cursor ghostel--cursor-char-pos))
    (if (and cursor (helixel-ghostel--prompt-active-p))
        (let* ((row (save-excursion
                      (goto-char cursor)
                      (cons (line-beginning-position)
                            (line-end-position))))
               (row-beg (car row))
               (row-end (cdr row))
               (left (helixel-ghostel--cursor-left-limit))
               (right (or (helixel-ghostel--input-end) cursor))
               (b (if (and left (>= beg row-beg) (<= beg row-end)
                          (< beg left))
                      left beg))
               (e (if (and right (>= end row-beg) (<= end row-end)
                          (> end right))
                      right end)))
          (cons b (max b e)))
      (cons beg end))))

(defun helixel-ghostel--clamp-selection ()
  "Clamp the selection's cursor-row endpoints to the typed input.
Keeps an `x' line selection from covering the prompt prefix, renderer
padding, a right prompt, or a trailing autosuggestion: endpoints on
the terminal cursor's row move to the typed-input bounds (see
`helixel-ghostel--clamp-to-input-range'), endpoints on other rows
stay whole (scrollback above the prompt).  Mark and point keep their
relative order.  Runs on the mark and point directly — a ghostel
redraw may have deactivated the region already — and no-ops with no
selection or an empty prompt row."
  (when (and (mark t) (/= (mark t) (point)))
    (let* ((forward (< (mark t) (point)))
           (clamped (helixel-ghostel--clamp-to-input-range
                     (min (mark t) (point)) (max (mark t) (point))))
           (beg (car clamped))
           (end (cdr clamped)))
      (if forward
          (progn (set-marker (mark-marker) beg)
                 (goto-char end))
        (progn (set-marker (mark-marker) end)
               (goto-char beg))))))

(defun helixel-ghostel--line-mode-clamp (beg end type)
  "Clamp BEG..END of TYPE to the line-mode input; return (BEG END TYPE).
A range that does not touch the input, or a block, is returned as is.
A linewise range becomes exclusive, so `d' and `c' on a line selection
clear the input without reaching the read-only text around it."
  (let ((start (marker-position ghostel--line-input-start))
        (input-end (marker-position ghostel--line-input-end)))
    (if (or (eq type 'block) (> beg input-end) (< end start))
        (list beg end type)
      (let ((b (min (max beg start) input-end)))
        (list b (max b (min end input-end))
              (if (memq type '(line screen-line)) 'exclusive type))))))


;; PTY-driven input editing.  Drive the shell's line editor (readline /
;; zle / prompt_toolkit) with arrow keys, backspaces, and bracketed paste
;; over the PTY.  Only meaningful in semi-char input mode.

(defun helixel-ghostel--terminal-echo-process ()
  "Return the process that carries the terminal's echo, or nil.
Direct PTY: `ghostel--process'.  tmux integration: the controller
subprocess (reached through `ghostel-tmux--controller-buffer', set in
the pane buffer).  Never the Emacs server, whose connection would
re-enter the eval loop when this runs from emacsclient."
  (or (and ghostel--process
           (process-live-p ghostel--process)
           ghostel--process)
      (when (and (boundp 'ghostel-tmux--controller-buffer)
                 (buffer-live-p ghostel-tmux--controller-buffer))
        (with-current-buffer ghostel-tmux--controller-buffer
          (and ghostel-tmux--controller-process
               (process-live-p ghostel-tmux--controller-process)
               ghostel-tmux--controller-process)))))

(defun helixel-ghostel--sync-render-quiescent (&optional deadline)
  "Serve PTY output and redraw timers for a bounded while.
Runs until DEADLINE (default ~0.3s) elapses: each slice waits for
process output when a process feeds this buffer (direct PTY, or the
tmux controller whose filter delivers pane data), else via `sit-for'
which serves the redraw timers for already-buffered output.  A
bracketed paste echo (shell redraw + cursor update) arrives in
bursts, and quitting on the first idle slice leaves
`ghostel--cursor-char-pos' inside the pasted text — so the loop does
NOT stop on silence, it always runs the full window.  Each slice
flushes the deferred redraw so the cursor position tracks the echo."
  (let ((proc (helixel-ghostel--terminal-echo-process))
        (end (or deadline (time-add (current-time) 0.3))))
    (while (time-less-p (current-time) end)
      (if proc
          (accept-process-output proc 0.05 nil t)
        (sit-for 0.05 t))
      (when ghostel--redraw-timer
        (ghostel--redraw-now (current-buffer))))
    (when ghostel--redraw-timer
      (ghostel--redraw-now (current-buffer)))))

(defun helixel-ghostel--sync-render ()
  "Drain pending PTY output so cursor state reflects the latest echo.
Loops `accept-process-output' on the terminal's echo process (capped
by `helixel-ghostel-sync-render-max-iterations'), then flushes any
deferred redraw.  The wait targets only the terminal process — a nil
process would also drain the Emacs server connection and re-enter the
eval loop from emacsclient."
  (when-let* ((proc (helixel-ghostel--terminal-echo-process)))
    (let ((iter 0))
      (while (and (< iter helixel-ghostel-sync-render-max-iterations)
                  (accept-process-output proc 0.05 nil t))
        (setq iter (1+ iter)))))
  (when ghostel--redraw-timer
    (ghostel--redraw-now (current-buffer))))

(defun helixel-ghostel-goto-input-position (pos)
  "Drive the terminal cursor and helixel point to buffer position POS.
On the cursor row a rightward target is clamped to
`helixel-ghostel--input-end', so the move never right-arrows across a
trailing autosuggestion, which the shell would accept (zsh-autosuggestions
/ fish).  A leftward one is clamped to the input start after a detected
prompt.  Only meaningful in semi-char mode.  Returns non-nil when it ran.
Both ends of the horizontal move are measured in buffer columns, so a
cell the renderer hides under an oversized glyph counts the same for the
cursor and the target."
  (when (and ghostel--term ghostel--cursor-pos)
    (let* ((start-col (if ghostel--cursor-char-pos
                          (save-excursion (goto-char ghostel--cursor-char-pos)
                                          (current-column))
                        (car ghostel--cursor-pos)))
           (start-row-vp (cdr ghostel--cursor-pos))
           (target-row-vp (or (ghostel--viewport-row-at pos) start-row-vp))
           (dy (- target-row-vp start-row-vp)))
      ;; The shell cannot move left into the prompt.
      (when (and (zerop dy) ghostel--cursor-char-pos)
        (if (> pos ghostel--cursor-char-pos)
            (setq pos (min pos (or (helixel-ghostel--input-end) pos)))
          (when-let* ((start (helixel-ghostel--cursor-left-limit)))
            (setq pos (max pos start)))))
      (let ((dx (- (save-excursion (goto-char pos) (current-column))
                   start-col)))
        (cond ((> dy 0) (dotimes (_ dy) (ghostel--send-encoded "down" "")))
              ((< dy 0) (dotimes (_ (abs dy)) (ghostel--send-encoded "up" ""))))
        (cond ((> dx 0) (dotimes (_ dx) (ghostel--send-encoded "right" "")))
              ((< dx 0) (dotimes (_ (abs dx)) (ghostel--send-encoded "left" ""))))
        (when (or (/= dx 0) (/= dy 0))
          (helixel-ghostel--sync-render))
        (goto-char pos)
        ;; Track the shell cursor in Emacs: tmux control mode reports
        ;; no pure cursor moves (no screen output), so the renderer
        ;; never refreshes `ghostel--cursor-char-pos' for a left/right
        ;; key.  We move it ourselves so the next motion computes its
        ;; delta from the true position.
        (when (zerop dy)
          (setq ghostel--cursor-char-pos pos))
        t))))

(defun helixel-ghostel-delete-input-region (beg end)
  "Delete BEG..END from input by backspacing over the PTY; return the count.
Soft-wrap newlines are skipped (renderer artifacts).  Leaves point at BEG;
the delete lands when the shell echoes it.  Semi-char only."
  (let ((count (length (ghostel--filter-soft-wraps
                        (buffer-substring beg end)))))
    (when (> count 0)
      (helixel-ghostel-goto-input-position end)
      (dotimes (_ count)
        (ghostel--send-encoded "backspace" ""))
      ;; Keep cursor state current for commands that continue editing.
      (helixel-ghostel--sync-render)
      (goto-char beg))
    count))

(defun helixel-ghostel-replace-input-region (beg end string)
  "Replace the BEG..END range with STRING via the terminal PTY.
Deletes the range with `helixel-ghostel-delete-input-region', then pastes
STRING through bracketed paste.  Only meaningful in `semi-char' mode."
  (let ((deleted (helixel-ghostel-delete-input-region beg end)))
    (when (and (> deleted 0) string (not (string-empty-p string)))
      (ghostel--paste-text string))
    deleted))


;; Helixel state hooks

(defun helixel-ghostel--sync-readonly-switches ()
  "Keep prompt jumps and point roaming in semi-char in non-insert states.
Normal, visual and motion states browse the buffer themselves, and the
terminal-aware i / a / j act only in semi-char.  Insert state follows
the live cursor, so ghostel's default input-mode switching applies there."
  (if (memq helixel--current-state '(normal visual motion))
      (setq-local ghostel-prompt-navigation-input-mode nil
                  ghostel-point-leave-input-mode nil)
    (kill-local-variable 'ghostel-prompt-navigation-input-mode)
    (kill-local-variable 'ghostel-point-leave-input-mode)))

(defun helixel-ghostel--sync-local-map ()
  "Make ghostel terminal capture yield outside helixel insert state.
In semi-char mode ghostel's local map binds almost every key to
`ghostel--send-event', which shadows the global keymap.  Normal,
visual and motion states expect helixel bindings and the global
keymap (with its remaps) to win, so swap the local map to
`ghostel-mode-map' — the sparse base map shared by ghostel's
read-only and Emacs modes.  It keeps ghostel's prefix commands, mouse
handling and remaps, but does not capture terminal input.  Insert state
restores `ghostel-semi-char-mode-map'.  Other input modes (`copy',
`emacs', `char', `line') are left untouched."
  (when (and helixel-ghostel-mode
             (derived-mode-p 'ghostel-mode)
             (boundp 'ghostel--input-mode)
             (eq ghostel--input-mode 'semi-char))
    (let ((target (if (memq helixel--current-state '(normal visual motion))
                      ghostel-mode-map
                    ghostel-semi-char-mode-map)))
      (unless (eq (current-local-map) target)
        (use-local-map target)))))

(defun helixel-ghostel--restore-local-map ()
  "Restore ghostel's semi-char local map on mode exit.
Only restores the map when it still points at the browse map
installed by `helixel-ghostel--sync-local-map'."
  (when (and (derived-mode-p 'ghostel-mode)
             (boundp 'ghostel--input-mode)
             (eq ghostel--input-mode 'semi-char)
             (eq (current-local-map) ghostel-mode-map))
    (use-local-map ghostel-semi-char-mode-map)))

(defun helixel-ghostel--after-leave-input-mode (&rest _)
  "Re-sync the ghostel local map after an input-mode switch.
`ghostel--leave-input-mode' installs `ghostel-semi-char-mode-map';
when helixel is in a non-insert state, swap back to the browse map
so terminal key capture stays off."
  (helixel-ghostel--sync-local-map))

(defun helixel-ghostel--on-state-change ()
  "React to helixel state changes in a ghostel buffer.
Runs on `helixel-state-change-hook' while `helixel-ghostel-mode' is on."
  (when (derived-mode-p 'ghostel-mode)
    (helixel-ghostel--sync-readonly-switches)
    (helixel-ghostel--sync-local-map)
    ;; Normal / visual / motion suppress ghostel's insert forwarding;
    ;; insert re-enables it so `buffer-read-only' clears and input
    ;; methods can compose.  Must run before `--insert-entry':
    ;; `ghostel-readonly-exit' inside it re-reads the flag via
    ;; `ghostel--insert-forwarding-live-p' when leaving copy/emacs mode.
    (helixel-ghostel--sync-forwarding)
    (when (helixel-insert-state-p)
      (helixel-ghostel--insert-entry))))

(defun helixel-ghostel--insert-entry ()
  "Drive the terminal cursor to point on helixel insert entry (safety net).
On a different row, snap point back to the cursor instead: up/down arrows
would be read as shell history navigation.  Insert entry first leaves
copy or Emacs mode."
  (when (and (helixel-insert-state-p)
             (memq ghostel--input-mode '(copy emacs)))
    ;; Keep a column on the cursor row, but not inside a detected prompt.
    (let ((col (and (ghostel-point-on-cursor-row-p) (current-column))))
      (ghostel-readonly-exit)
      (helixel-ghostel--reset-cursor-point)
      (when col
        (move-to-column col)
        (when-let* ((start (helixel-ghostel--cursor-left-limit)))
          (goto-char (max (point) start)))))
    (setq helixel--current-state 'normal)
    (helixel--switch-state 'insert))
  (when (helixel-ghostel--prompt-active-p)
    (let ((trow (cdr ghostel--cursor-pos))
          (erow (or (helixel-ghostel--point-viewport-row) 0)))
      (if (= erow trow)
          (helixel-ghostel-goto-input-position (point))
        (helixel-ghostel--reset-cursor-point)))))

(defun helixel-ghostel--motion-state-p ()
  "Return non-nil in helixel normal, visual or motion state.
These states roam the rendered buffer with helixel motions."
  (memq helixel--current-state '(normal visual motion)))

(defun helixel-ghostel--readonly-enter ()
  "Leave helixel insert state so motion keys browse the read-only buffer.
Runs on `ghostel-readonly-enter-hook' when a read-only mode (copy or
Emacs) is entered while helixel is in insert state."
  (when (helixel-insert-state-p)
    (helixel-enter-normal-state)))

(defun helixel-ghostel--escape-stay ()
  "Keep helixel state transitions from yanking point around.
Reserved for future buffer-local tweaks on mode entry; currently a no-op
placeholder that documents the insertion point."
  nil)


;; Cursor synchronization

(defun helixel-ghostel--scrollback-lines ()
  "Return the count of scrollback lines above the viewport."
  (max 0 (- (count-lines (point-min) (point-max)) ghostel--term-rows)))

(defun helixel-ghostel--reset-cursor-point ()
  "Move Emacs point to the terminal cursor."
  (cond
   (ghostel--cursor-char-pos (goto-char ghostel--cursor-char-pos))
   ((and ghostel--term ghostel--term-rows ghostel--cursor-pos)
    (goto-char (point-min))
    (forward-line (+ (helixel-ghostel--scrollback-lines)
                     (cdr ghostel--cursor-pos)))
    (move-to-column (car ghostel--cursor-pos)))))

(defun helixel-ghostel--point-viewport-row ()
  "Return the viewport row of point, 0-indexed, or nil.
Comparable to `ghostel--cursor-pos''s row."
  (when ghostel--term-rows
    (- (line-number-at-pos (point) t) 1
       (helixel-ghostel--scrollback-lines))))

(defun helixel-ghostel--following-window-p ()
  "Return non-nil when the buffer's window follows the live output.
No window showing the buffer counts as following."
  (let ((win (get-buffer-window (current-buffer) t)))
    (or (null win) (ghostel--window-anchored-p win))))

(defun helixel-ghostel--cursor-bol ()
  "Return the start of the terminal cursor's line, or nil."
  (when ghostel--cursor-char-pos
    (save-excursion
      (goto-char ghostel--cursor-char-pos)
      (line-beginning-position))))

(defun helixel-ghostel--return-to-input-row ()
  "Snap point back to the live shell cursor when browsing scrollback.
PTY-routed editing commands must target the input row.  A point that
roamed above it would clamp against scrollback positions and either
no-op or send stray arrow/backspace keys.  Clear any scrollback
selection first so rebuilt ranges cannot span read-only text."
  (when (and (helixel-ghostel--prompt-active-p)
             (not (helixel-ghostel--line-mode-active-p))
             ghostel--term
             ghostel--cursor-pos
             (not (ghostel-point-on-cursor-row-p)))
    (setq helixel--pending-sel nil)
    (deactivate-mark)
    (helixel-ghostel--clear-selection-overlay)
    (helixel-ghostel--reset-cursor-point)))

;; Redraw: preserve helixel point/selection semantics.  Point follows the
;; cursor in insert state; in normal/visual state it follows exactly while
;; parked at the cursor, and keeps its column and its row offset from the
;; cursor while elsewhere on or below the cursor's row.  Above that row
;; point stays put.  Region markers are restored around the redraw.

(defun helixel-ghostel--action-markers ()
  "Return markers owned by the live action, last action, and event ring.
Ghostel redraws can rewrite rendered rows in ways that collapse markers
inside them; snapshotting these lets the redraw advice restore action
span positions for `;' cycling and repeat."
  (let (markers)
    (dolist (action (append (list helixel--live-action helixel-last-action)
                            helixel--action-ring))
      (when (helixel-action-p action)
        (let ((mr (helixel-action-mark-region action))
              (sp (helixel-action-start-point action)))
          (when (consp mr)
            (when (markerp (car mr)) (push (car mr) markers))
            (when (markerp (cdr mr)) (push (cdr mr) markers)))
          (when (markerp sp) (push sp markers)))))
    markers))

(defun helixel-ghostel--around-redraw (orig-fn buffer &optional force)
  "Apply helixel point/selection handling around `ghostel--redraw-now'.
ORIG-FN is the advised function (BUFFER, FORCE).  This runs at the
elisp redraw layer — AFTER `ghostel--redraw-now' has called the native
renderer and `ghostel--deactivate-repainted-region' has dropped any
region the redraw rewrote — so restoring the selection here wins over
that deactivation."
  (if (and (buffer-live-p buffer)
           (with-current-buffer buffer
             (and helixel-ghostel-mode
                  (not (ghostel-alt-screen-p)))))
      (with-current-buffer buffer
        (let* ((region-active (use-region-p))
             ;; Sampled pre-render (window check included): only then does
             ;; point on or below the cursor's row mean the user has not
             ;; left the prompt; the render advances the cursor and a burst
             ;; un-anchors the window.
             (cursor-bol (helixel-ghostel--cursor-bol))
             (riding (and (helixel-ghostel--motion-state-p)
                          (eq ghostel--input-mode 'semi-char)
                          cursor-bol
                          (>= (point) cursor-bol)
                          (helixel-ghostel--following-window-p)))
             (tracked (and riding (= (point) ghostel--cursor-char-pos)))
             (saved-rows (and riding (not tracked)
                              (count-lines cursor-bol
                                           (line-beginning-position))))
             (saved-col (and saved-rows (current-column)))
             ;; Save any active region — visual state OR a normal-state
             ;; word selection (`w') — so a redraw cannot drop its
             ;; highlight before the operator (`d') consumes it.
             ;; Keep point/mark orientation: motion puts point at the
             ;; moving head and mark at the anchor.
             (saved-point (and region-active (point)))
             (saved-mark (and region-active (mark t)))
             (saved-action-markers
              (mapcar (lambda (m) (cons m (marker-position m)))
                      (helixel-ghostel--action-markers)))
             ;; `ghostel--redraw-now' does not return the rendered flag;
             ;; it sets `ghostel--pending-redraw' to t on entry and clears
             ;; it on a successful render, so check that state too.
             (rendered (or (funcall orig-fn buffer force)
                           (and (boundp 'ghostel--pending-redraw)
                                (null ghostel--pending-redraw)))))
        (when rendered
          (cond
           ;; Exact target; column geometry can diverge on wide glyphs.
           (tracked
            (when ghostel--cursor-char-pos
              (goto-char ghostel--cursor-char-pos)))
           ;; Roamed on or below the cursor's row: keep the row offset and
           ;; the column.
           (saved-col
            (when ghostel--cursor-char-pos
              (goto-char ghostel--cursor-char-pos)
              (forward-line saved-rows)
              ;; The buffer ends in an empty line below the last row.
              (when (and (eobp) (bolp))
                (forward-line -1))
              (move-to-column saved-col)))
           ;; Don't drag point to the cursor while the user reads scrollback;
           ;; redisplay would yank the viewport back to the bottom each frame.
           ;; A `ghostel-inhibit-anchor-functions' veto (e.g. a compile
           ;; buffer with `compilation-scroll-output' nil) blocks the drag
           ;; the same way it blocks the window anchor.
           ((and (helixel-insert-state-p)
                 (helixel-ghostel--following-window-p)
                 (not (run-hook-with-args-until-success
                       'ghostel-inhibit-anchor-functions
                       (get-buffer-window (current-buffer) t) nil)))
            (helixel-ghostel--reset-cursor-point)))
          (dolist (entry saved-action-markers)
            (when (cdr entry)
              (set-marker (car entry) (cdr entry))))
          (when (and saved-point saved-mark)
            (let ((pmax (point-max)))
              (when (and (<= saved-point pmax) (<= saved-mark pmax))
                ;; Re-activate the region around the redrawn buffer with
                ;; the original point/mark orientation.
                (goto-char saved-point)
                (push-mark saved-mark t t)))))
          rendered))
    (funcall orig-fn buffer force)))

(defun helixel-ghostel--anchor-inhibit (_window force)
  "Keep ghostel's redraw anchor off a point roaming off the live cursor.
A `ghostel-inhibit-anchor-functions' entry for a motion-capable helixel
state with point off the cursor: returns t above the cursor's row and
`keep-point' on or below it.  Returns nil when FORCE."
  (and (not force)
       (helixel-ghostel--prompt-active-p)
       (helixel-ghostel--motion-state-p)
       ghostel--cursor-char-pos
       (/= (point) ghostel--cursor-char-pos)
       (if (< (point) (helixel-ghostel--cursor-bol)) t 'keep-point)))

;; Cursor style: helixel state minor modes own `cursor-type' (bar in
;; insert, box elsewhere); no `ghostel--apply-cursor-style' advice needed.
;; We only end any terminal-driven blink that a full-screen app left
;; running before we exited the alt-screen.

(defun helixel-ghostel--stop-terminal-blink ()
  "Stop a terminal-driven cursor blink left over from alt-screen.
Called on mode entry; helixel state modes own the cursor from here on."
  (when (and helixel-ghostel-mode ghostel--term
             (not (ghostel-alt-screen-p)))
    (ghostel--cursor-blink-stop)))


;; i / a / I / A: enter insert state with the PTY cursor driven to point.

(defun helixel-ghostel--insert-from-readonly ()
  "Enter insert state from a read-only copy or Emacs mode.
Exits the read-only mode first, so the state-change hook
\=`helixel-ghostel--insert-entry\=' sees a live semi-char prompt and
syncs the shell cursor to point."
  (when (memq ghostel--input-mode '(copy emacs))
    (ghostel-readonly-exit))
  (helixel-enter-insert-state))

(defun helixel-ghostel-insert ()
  "Enter helixel insert state at point, driving the shell cursor to match."
  (interactive)
  (cond
   ((memq ghostel--input-mode '(copy emacs))
    (helixel-ghostel--insert-from-readonly))
   ((not (helixel-ghostel--prompt-active-p))
    (helixel-ghostel--fallback-edit #'helixel-insert))
   ((not (ghostel-point-on-cursor-row-p))
    (when-let* ((target (ghostel-input-start-point)))
      (helixel-ghostel-goto-input-position target))
    (helixel-enter-insert-state))
   (t
    (let* ((input-end (helixel-ghostel--input-end))
           (target (if input-end (min (point) input-end) (point))))
      (helixel-ghostel-goto-input-position target))
    (helixel-enter-insert-state))))

(defun helixel-ghostel-insert-line ()
  "Move to the start of input on the current line, then enter insert."
  (interactive)
  (cond
   ((memq ghostel--input-mode '(copy emacs))
    (helixel-ghostel--insert-from-readonly))
   ((helixel-ghostel--prompt-active-p)
    (when-let* ((target (ghostel-input-start-point)))
      (helixel-ghostel-goto-input-position target))
    (helixel-enter-insert-state))
   ((helixel-ghostel--line-mode-active-p)
    (goto-char (marker-position ghostel--line-input-start))
    (helixel-enter-insert-state))
   (t (helixel-ghostel--fallback-edit #'helixel-insert-beginning-line))))

(defun helixel-ghostel-append ()
  "Append after point, driving the shell cursor to match."
  (interactive)
  (cond
   ((memq ghostel--input-mode '(copy emacs))
    (helixel-ghostel--insert-from-readonly))
   ((not (helixel-ghostel--prompt-active-p))
    (helixel-ghostel--fallback-edit #'helixel-insert-after))
   ((not (ghostel-point-on-cursor-row-p))
    (when-let* ((target (ghostel-input-start-point)))
      (helixel-ghostel-goto-input-position target))
    (helixel-enter-insert-state))
   (t
    (let* ((cur (ghostel-cursor-point))
           (target
            (if (and cur (>= (point) cur)
                     (save-excursion
                       (goto-char cur)
                       (or (eolp) (looking-at-p "[ \t]"))))
                (point)
              (let ((input-end (helixel-ghostel--input-end)))
                (min (1+ (point)) (or input-end (1+ (point))))))))
      (helixel-ghostel-goto-input-position target))
    (helixel-enter-insert-state))))

(defun helixel-ghostel-append-line ()
  "Move to the end of input on the current line, then enter insert."
  (interactive)
  (cond
   ((memq ghostel--input-mode '(copy emacs))
    (helixel-ghostel--insert-from-readonly))
   ((helixel-ghostel--prompt-active-p)
    (when-let* ((target (helixel-ghostel--input-end)))
      (helixel-ghostel-goto-input-position target))
    (helixel-enter-insert-state))
   ((helixel-ghostel--line-mode-active-p)
    (goto-char (marker-position ghostel--line-input-end))
    (helixel-enter-insert-state))
   (t (helixel-ghostel--fallback-edit #'helixel-insert-after-end-line))))

(defun helixel-ghostel-insert-exit ()
  "Exit helixel insert state; in line mode send the input first."
  (interactive)
  (cond
   ((helixel-ghostel--line-mode-active-p)
    (ghostel-line-mode-send)
    (helixel-enter-normal-state))
   (t (helixel-insert-exit))))


;; Delete / Change / Replace / Paste / Undo

(defun helixel-ghostel--do-delete (beg end type &optional no-kill)
  "Delete clamped BEG..END of TYPE over the PTY.
In semi-char the delete is sent as backspaces; in line mode the range
is deleted from the buffer (user-owned text).  Return non-nil when the
range was non-empty.  With NO-KILL non-nil the deleted text is not
pushed to the kill ring (Helix black-hole semantics for `D')."
  (let* ((clamped (helixel-ghostel--clamp beg end))
         (b (car clamped))
         (e (cdr clamped)))
    (unless (= b e)
      (let ((text (filter-buffer-substring b e)))
        ;; Small deletes populate the small-delete register like
        ;; `helixel-kill' does for in-buffer deletes.
        (unless (or no-kill (string-match-p "\n" text))
          (kill-new text))
        (cond
         ((helixel-ghostel--line-mode-active-p)
          (let ((inhibit-read-only t))
            (delete-region b e)
            (goto-char b)))
         (t
          (cond
           ((eq type 'block)
            (let ((n 0))
              (save-excursion
                (goto-char b)
                (while (< (point) e)
                  (setq n (+ n (helixel-ghostel-delete-input-region
                                (point) (min (line-end-position) e))))
                  (forward-line 1)))
              n))
           (t (helixel-ghostel-delete-input-region b e)))))))))

(defun helixel-ghostel--maybe-visual-range ()
  "Return (BEG END TYPE) for the pending helixel selection, or nil.
Consume the selection state the way `helixel-kill' would: clamp to the
input region and expand line selections to full lines.

Ghostel redraws clear the region: shell output repaints rows the
selection covers, and ghostel's own hook clears the selection then.
The mark MARKER itself survives, and
motions always leave a movement `helixel--pending-sel'.  When the
region is inactive but a movement selection is pending, rebuild the
range from the mark and point.  Without this, `w' followed by `d'
deleted one character instead of the selected span whenever the shell
echoed in between.  Line selections rebuild the same way: `x' leaves
a line `helixel--pending-sel', and the redraw that deactivates its
region must not make `y' copy nothing.

The range is clamped per endpoint to the typed input on the terminal
cursor's row (`helixel-ghostel--clamp-to-input-range'): `y' must not
copy prompt text, and `r' must not backspace into the prompt.  Line
mode is untouched — its marker clamp runs downstream."
  (or (when (use-region-p)
        (let* ((beg (region-beginning))
               (end (region-end))
               (type (helixel--region-type))
               (clamped (helixel-ghostel--clamp-to-input-range beg end)))
          (list (car clamped) (cdr clamped) (or type 'char))))
      (when (and helixel--pending-sel
                 (memq (helixel-sel-kind helixel--pending-sel)
                       '(helixel-movement-sel helixel-line-sel))
                 (mark t)
                 (/= (mark t) (point)))
        (let ((clamped (helixel-ghostel--clamp-to-input-range
                        (min (mark t) (point))
                        (max (mark t) (point)))))
          (list (car clamped) (cdr clamped) 'char)))))

(defun helixel-ghostel-kill ()
  "Delete the current selection over the PTY.  Covers d and D."
  (interactive)
  (cond
   ((not (helixel-ghostel--editing-p))
    (helixel-ghostel--fallback-edit #'helixel-kill))
   ((helixel-ghostel--line-mode-active-p)
    (pcase-let* ((`(,beg ,end ,type)
                  (helixel-ghostel--maybe-visual-range))
                 (`(,b ,e ,clamped-type)
                  (if beg
                      (helixel-ghostel--line-mode-clamp beg end type)
                    (list (point) (point) 'char))))
      ;; Like a linewise delete on a buffer's last line, take the
      ;; newline before the input when the range spans it.
      (when (and (memq type '(line screen-line))
                 (= e ghostel--line-input-end)
                 (> b ghostel--line-input-start)
                 (eq (char-before b) ?\n))
        (setq b (1- b)))
      (unless (and (= b e) beg (< beg end))
        (helixel-ghostel--do-delete b e clamped-type))
      (helixel-clear-data)))
   (t
    (helixel-ghostel--return-to-input-row)
    (pcase-let* ((`(,beg ,end ,type)
                  (helixel-ghostel--maybe-visual-range)))
      (if beg
          (progn
            ;; `--do-delete' clamps, stores the text in the kill ring,
            ;; and deletes over the PTY (per-row for block ranges).
            (helixel-ghostel--do-delete beg end type)
            (helixel-clear-data)
            (helixel-ghostel--clear-selection-overlay))
        ;; No selection: delete one character (the helixel no-selection
        ;; kill semantics) or nothing at the input edge.
        (unless (>= (point) (or (helixel-ghostel--input-end) (point-max)))
          (helixel-ghostel--do-delete (point) (1+ (point)) 'char)))))))

(defun helixel-ghostel-delete ()
  "Delete the selection over the PTY without touching the kill ring.
Same PTY routing as `helixel-ghostel-kill'; the register write is
replaced with an empty string, matching Helix black-hole semantics
for `D'."
  (interactive)
  (cond
   ((not (helixel-ghostel--editing-p))
    (helixel-ghostel--fallback-edit #'helixel-delete))
   (t
    (helixel-ghostel--return-to-input-row)
    (pcase-let* ((`(,beg ,end ,type)
                  (helixel-ghostel--maybe-visual-range)))
      (if beg
          (progn
            (helixel-ghostel--do-delete beg end type t)
            (helixel-clear-data)
            (helixel-ghostel--clear-selection-overlay))
        (unless (>= (point) (or (helixel-ghostel--input-end) (point-max)))
          (helixel-ghostel--do-delete (point) (1+ (point)) 'char t)))))))

(defun helixel-ghostel-delete-backward-char ()
  "Delete the character before the cursor over the PTY."
  (interactive)
  (if (not (helixel-ghostel--prompt-active-p))
      (helixel-ghostel--fallback-edit #'helixel-delete-backward-char)
    (let ((cur (ghostel-cursor-point))
          (start (helixel-ghostel--cursor-left-limit)))
      (if (or (and start (<= cur start))
              (= cur (or (helixel-ghostel--input-start) (point-min))))
          ;; Cursor sits at the input start: nothing to delete.
          nil
        (ghostel--send-encoded "backspace" "")
        (helixel-ghostel--sync-render)))))

(defun helixel-ghostel-delete-backward-word ()
  "Delete the word before the cursor over the PTY.
Sends `C-w' (readline / zle delete-word-backward)."
  (interactive)
  (if (not (helixel-ghostel--prompt-active-p))
      (helixel-ghostel--fallback-edit #'helixel-delete-backward-word)
    (ghostel--send-encoded "w" "ctrl")
    (helixel-ghostel--sync-render)))

(defun helixel-ghostel-change ()
  "Clear the selection over the PTY, then enter helixel insert state.
PTY-routed in semi-char.  Covers c and cc."
  (interactive)
  (cond
   ((not (helixel-ghostel--editing-p))
    (helixel-ghostel--fallback-edit #'helixel-change))
   (t
    (helixel-ghostel-kill)
    (helixel-ghostel-insert))))

(defun helixel-ghostel-change-noyank ()
  "Clear the selection over the PTY, then enter helixel insert state.
Same PTY routing as `helixel-ghostel-change' but without touching the
kill ring (Helix `C' black-hole semantics)."
  (interactive)
  (cond
   ((not (helixel-ghostel--editing-p))
    (helixel-ghostel--fallback-edit #'helixel-change-noyank))
   (t
    (helixel-ghostel-delete)
    (helixel-ghostel-insert))))

(defun helixel-ghostel-kill-ring-save ()
  "Copy the selection into the kill ring without editing the PTY.
The selected text lives in the rendered buffer, so a plain buffer copy
is accurate; no shell cursor movement is needed.  Covers y.
Like `d'/`x', exits visual and clears the selection overlay — the
highlight does not survive the copy."
  (interactive)
  (cond
   ((not (helixel-ghostel--editing-p))
    (helixel-ghostel--fallback-edit #'helixel-kill-ring-save))
   (t
    (when-let* ((range (helixel-ghostel--maybe-visual-range)))
      (let ((text (filter-buffer-substring (car range) (cadr range))))
        (unless (string-empty-p text)
          (kill-new text))))
    (helixel-clear-data)
    (helixel-ghostel--clear-selection-overlay))))

(defun helixel-ghostel-replace ()
  "Replace the selection with the latest kill over the PTY.  Covers r.
With a selection the shell cursor is driven to the range end first
\(the backspace position), the clamped range is deleted with
backspaces, and the kill ring entry is bracket-pasted; afterwards
Emacs point follows the shell cursor to the end of the pasted text
so the next motion starts from the true cell.  Without a selection
the paste lands at point — the vanilla `helixel-replace' default
\(`helixel-replace-delete-char-p' nil, insert without deleting).
Falls back to vanilla when the kill ring is empty; nothing is pasted
when the terminal cursor position is unknown."
  (interactive)
  (cond
   ((not (helixel-ghostel--editing-p))
    (helixel-ghostel--fallback-edit #'helixel-replace))
   (t
    (helixel-ghostel--return-to-input-row)
    (if (= 0 (length kill-ring))
        (message "Nothing to yank")
      (let ((range (helixel-ghostel--maybe-visual-range)))
        (if range
            (if (not (helixel-ghostel--goto-paste-point (cadr range)))
                (message "helixel-ghostel: replace skipped, \
terminal cursor unknown")
              (helixel-ghostel-replace-input-region
               (car range) (cadr range) (current-kill 0))
              (helixel-ghostel--paste-restore-point))
          (helixel-ghostel--do-paste 1 nil t)))
      (helixel-clear-data)))))

(defun helixel-ghostel--noop-or-fallback (cmd)
  "Run CMD via `helixel-ghostel--fallback-edit'.
Shared body for editing commands with no meaningful PTY equivalent
\(indent, join, comment, fill, toggle-case, shell, swap, `yank-pop').
On a live ghostel grid they become no-ops; elsewhere they degrade to
the vanilla command."
  (helixel-ghostel--fallback-edit cmd))

(defun helixel-ghostel-indent-left ()
  "Indent the selection, degraded on a live ghostel grid.  Covers <."
  (interactive)
  (helixel-ghostel--noop-or-fallback #'helixel-indent-left))
(defun helixel-ghostel-indent-right ()
  "Indent the selection, degraded on a live ghostel grid.  Covers >."
  (interactive)
  (helixel-ghostel--noop-or-fallback #'helixel-indent-right))
(defun helixel-ghostel-toggle-case ()
  "Toggle case, degraded on a live ghostel grid.  Covers ~."
  (interactive)
  (helixel-ghostel--noop-or-fallback #'helixel-toggle-case))
(defun helixel-ghostel-join-lines ()
  "Join lines, degraded on a live ghostel grid.  Covers J."
  (interactive)
  (helixel-ghostel--noop-or-fallback #'helixel-join-lines))
(defun helixel-ghostel-comment-toggle ()
  "Toggle comments, degraded on a live ghostel grid."
  (interactive)
  (helixel-ghostel--noop-or-fallback #'helixel-comment-toggle))
(defun helixel-ghostel-fill ()
  "Fill the selection, degraded on a live ghostel grid."
  (interactive)
  (helixel-ghostel--noop-or-fallback #'helixel-fill))
(defun helixel-ghostel-shell-command ()
  "Run a shell command, degraded on a live ghostel grid.  Covers !."
  (interactive)
  (helixel-ghostel--noop-or-fallback #'helixel-shell-command))
(defun helixel-ghostel-swap ()
  "Swap selections, degraded on a live ghostel grid.  Covers S."
  (interactive)
  (helixel-ghostel--noop-or-fallback #'helixel-swap))
(defun helixel-ghostel-yank-pop ()
  "Cycle the kill ring, degraded on a live ghostel grid."
  (interactive)
  (helixel-ghostel--noop-or-fallback #'helixel-yank-pop))

(defun helixel-ghostel-change-line ()
  "Change from point through end of input over the PTY.  Covers C."
  (interactive)
  (cond
   ((not (helixel-ghostel--editing-p))
    (helixel-ghostel--fallback-edit #'helixel-change))
   ((helixel-ghostel--prompt-active-p)
    (helixel-ghostel--return-to-input-row)
    (when-let* ((input-end (helixel-ghostel--input-end)))
      (helixel-ghostel-delete-input-region (point) input-end))
    (helixel-ghostel-insert))
   (t (helixel-ghostel-change))))

(defun helixel-ghostel-replace-char ()
  "Replace the selected input with one typed character over the PTY.
Reads the character like `helixel-replace-char', then drives the
shell cursor to the range end (the backspace position), deletes the
clamped range with backspaces and bracket-pastes the replacement so
the count matches.  Without a selection the character at point is
replaced (vanilla `helixel-replace-char' semantics).  Nothing happens
when the terminal cursor position is unknown."
  (interactive)
  (if (not (helixel-ghostel--prompt-active-p))
      (helixel-ghostel--fallback-edit #'helixel-replace-char)
    (helixel-ghostel--return-to-input-row)
    (let* ((char (read-char "Replace with: "))
           (range (helixel-ghostel--maybe-visual-range))
           (beg (or (car range) (point)))
           (end (or (cadr range) (min (1+ (point)) (point-max))))
           (clamped (helixel-ghostel--clamp beg end))
           (b (car clamped))
           (e (cdr clamped))
           (count (length (ghostel--filter-soft-wraps
                           (buffer-substring b e)))))
      (when (and char (> count 0))
        (if (not (helixel-ghostel--goto-paste-point e))
            (message "helixel-ghostel: replace skipped, \
terminal cursor unknown")
          (helixel-ghostel-replace-input-region
           b e (make-string count char))
          (helixel-ghostel--paste-restore-point))))))

(defun helixel-ghostel--clamp-pos (pos)
  "Clamp POS into the editable input region; return the position.
Unlike `helixel-ghostel--clamp' (which never inverts a range), a
position above `helixel-ghostel--input-end' is lowered to it: a paste
or point restore must land inside the typed input, never on padding
or a trailing autosuggestion."
  (let ((start (helixel-ghostel--input-start))
        (end (helixel-ghostel--input-end)))
    (when start (setq pos (max pos start)))
    (when end (setq pos (min pos end)))
    pos))

(defun helixel-ghostel--paste-anchor (before)
  "Return the buffer position where a PTY paste should land.
BEFORE selects Helix `P' semantics, otherwise `p'.  With an active
selection or a pending movement selection (see
`helixel-ghostel--maybe-visual-range'), `p' pastes after the
selection end and `P' before its start — the vanilla `helixel-yank'
/ `helixel-yank-before' positioning.  Without a selection the live
SHELL cursor is the anchor for both `p' and `P': the shell INSERTS
at its cursor cell, so the text lands right after the existing
input with no cursor move at all.  Anchoring at Emacs point instead
would drive the shell cursor across the input first, and after
roaming the scrollback the clamp lands at the input start — the
text went before the typed input.  When the echo has not reported a
cursor position, point is used as before, clamped into the input
region.  The shell cursor lands exactly here: no skip arrow is
involved — a right arrow past a trailing autosuggestion would accept
it (zsh-autosuggestions / fish)."
  (let* ((range (helixel-ghostel--maybe-visual-range))
         ;; The live shell cursor clamped into the editable input;
         ;; nil when the echo has not reported it yet.
         (cur (and ghostel--cursor-char-pos
                   (helixel-ghostel--clamp-pos
                    ghostel--cursor-char-pos))))
    (cond
     (range (if before (car range) (cadr range)))
     ;; Shell cursor known: paste AT the shell's true position.  The
     ;; shell INSERTS at its cursor cell (text to the right shifts
     ;; right), so both `P' and `p' paste at the cursor itself when no
     ;; selection is pending — an anchor of cursor+1 for `p' would send
     ;; a right arrow first, and at the end of typed input
     ;; zsh-autosuggestions binds forward-char to ACCEPT: the right
     ;; arrow takes the grey suggestion, which is then followed by the
     ;; paste ("the suggestion gets selected and pasted").  With a
     ;; selection the shell cursor was already driven to its end for
     ;; `p' (start for `P') before the deletion, and the anchor is
     ;; where the text goes.
     (cur cur)
     (t (helixel-ghostel--clamp-pos (point))))))

(defun helixel-ghostel--goto-paste-point (pos)
  "Drive the shell cursor to POS for a paste; return non-nil on success.
Drains the echo quiescently first (`helixel-ghostel--sync-render-quiescent')
so `ghostel--cursor-char-pos' reflects the LATEST shell state — a
single-burst drain would measure the arrow-key count from a stale
cell, and the paste would land beside the intended position.  Then
runs `helixel-ghostel-goto-input-position' (which clamps POS inside
the editable input).  Returns nil when the terminal cursor position
is unknown (`ghostel--cursor-pos' nil — e.g. the tmux integration):
pasting then would land at a stale PTY cursor."
  (helixel-ghostel--sync-render-quiescent)
  (helixel-ghostel-goto-input-position pos))

(defun helixel-ghostel--paste-display-width (text)
  "Return the display width of TEXT's last line in terminal cells.
The shell cursor after a bracketed paste lands at the end of the
inserted text, so the LAST line's width is what advances the cursor
from the anchor cell.  CJK/wide glyphs count as two cells per
`string-width', combining characters as zero, and a trailing
newline contributes nothing."
  (let ((last-line (car (last (split-string text "\n")))))
    (string-width last-line)))

(defun helixel-ghostel--paste-restore-point (&optional end)
  "Align Emacs point with the shell cursor after a PTY paste.
The echo of a paste (shell redraw + cursor update) arrives in bursts;
a drain that stops on one idle slice reports a cursor INSIDE the
pasted text — point would end up in the middle of the pasted text.
The final cursor position is KNOWN: the shell inserts TEXT at its
cursor cell and the cursor ends END cells past it (END is the paste's
display width × count, see `helixel-ghostel--paste-display-width').
The drain waits until the reported cursor reaches anchor + END —
bounded — before reading `ghostel-cursor-point'; on timeout it takes
whatever the echo reports.  With END nil (the replace path: the
backspaces make the arithmetic non-trivial) only the quiescent drain
guards the read.  Point is clamped into the editable input."
  (helixel-ghostel--sync-render-quiescent)
  (when end
    ;; Keep draining while the echo still trails the known end.
    (let* ((deadline (time-add (current-time) 0.5))
           (proc (helixel-ghostel--terminal-echo-process))
           (target (when ghostel--cursor-char-pos
                     (+ ghostel--cursor-char-pos end))))
      (while (and proc target
                  (time-less-p (current-time) deadline)
                  ghostel--cursor-char-pos
                  (< ghostel--cursor-char-pos target)
                  (accept-process-output proc 0.05 nil t))
        (when ghostel--redraw-timer
          (ghostel--redraw-now (current-buffer))))))
  (when-let* ((pos (ghostel-cursor-point)))
    (goto-char (helixel-ghostel--clamp-pos pos))))

(defun helixel-ghostel--do-paste (count register before)
  "Bracketed-paste the register/kill text COUNT times via the PTY.
REGISTER selects the source register (nil = latest kill).  BEFORE
selects Helix `P' semantics, otherwise `p'.

The shell cursor is first driven to the paste anchor
\(`helixel-ghostel--paste-anchor'): with a selection, `p' pastes
after the selection end and `P' before its start; without one, at
the shell's own cursor (just after it for `p').  The shell inserts
exactly at its cursor cell, so no skip arrow is involved — a `right'
key past a trailing autosuggestion would accept it.  When the
terminal cursor position is unknown, nothing is pasted and the user
is told — pasting at a stale PTY cursor would corrupt the input.
Each repetition re-sends the text at the same cell, so counted
pastes repeat in place instead of drifting one cell per repetition.

Afterwards Emacs `point' follows the shell cursor
\(`helixel-ghostel--paste-restore-point'): the echo is drained
quiescently first so the reported cell is the FINAL one — the shell
inserts TEXT at its cursor cell and the cursor ends just after it —
not a mid-burst position inside the pasted text."
  (let* ((text (if register
                   (cdr (assq register register-alist))
                 (current-kill 0)))
         (n (prefix-numeric-value count))
         (anchor (helixel-ghostel--paste-anchor before)))
    (when text
      (if (not (helixel-ghostel--goto-paste-point anchor))
          (message "helixel-ghostel: paste skipped, terminal cursor unknown")
        (dotimes (_ n)
          (ghostel--paste-text text))
        (helixel-ghostel--paste-restore-point
         (* n (helixel-ghostel--paste-display-width text)))))))

(defun helixel-ghostel-yank (&optional count register)
  "Paste after the selection or after the live shell cursor COUNT times.
Covers p.  REGISTER selects the source register (nil = latest kill).
The anchor is the selection end with a pending selection, else the
shell cursor itself (see `helixel-ghostel--paste-anchor') — Emacs
point never drags the shell cursor across the input before a
paste.  Afterwards Emacs point follows the shell cursor so the next
motion measures its delta from the true cell.  See
`helixel-ghostel--do-paste' for the PTY mechanics."
  (interactive (list current-prefix-arg helixel--current-register))
  (if (not (helixel-ghostel--prompt-active-p))
      (helixel-ghostel--fallback-edit #'helixel-yank)
    (helixel-ghostel--return-to-input-row)
    (helixel-ghostel--do-paste count register nil)
    (helixel-clear-data)))

(defun helixel-ghostel-yank-before (&optional count register)
  "Paste before the selection or at the live shell cursor COUNT times.
Covers P.  REGISTER selects the source register (nil = latest kill).
The anchor is the selection start with a pending selection, else
the shell cursor itself (see `helixel-ghostel--paste-anchor').
See `helixel-ghostel--do-paste' for the PTY mechanics."
  (interactive (list current-prefix-arg helixel--current-register))
  (if (not (helixel-ghostel--prompt-active-p))
      (helixel-ghostel--fallback-edit #'helixel-yank-before)
    (helixel-ghostel--return-to-input-row)
    (helixel-ghostel--do-paste count register t)
    (helixel-clear-data)))

(defun helixel-ghostel-undo (count)
  "Send Ctrl-_ (readline undo) COUNT times.  Covers u."
  (interactive "p")
  (if (not (helixel-ghostel--prompt-active-p))
      (helixel-ghostel--fallback-edit #'undo)
    (dotimes (_ (or count 1))
      (ghostel--send-encoded "_" "ctrl"))
    (helixel-ghostel--sync-render)))

(defun helixel-ghostel-redo (_count)
  "Run helixel redo when not editing live terminal input.
_COUNT is the prefix argument, ignored (the PTY path never runs it)."
  (interactive "p")
  (if (not (helixel-ghostel--prompt-active-p))
      (helixel-ghostel--fallback-edit #'undo-redo)
    (message "Redo not supported in terminal")))

(defun helixel-ghostel-open-line-below ()
  "Send a newline below the cursor over the PTY.  Covers o."
  (interactive)
  (if (not (helixel-ghostel--prompt-active-p))
      (helixel-ghostel--fallback-edit #'helixel-insert-newline)
    (ghostel--send-encoded "return" "")
    (helixel-ghostel--sync-render)))

(defun helixel-ghostel-open-line-above ()
  "Send an up arrow then an empty line over the PTY.  Covers O.
A shell prompt cannot open a blank line above the current one without
multiline editing support, so we send up-arrow + RET: for readline the
history entry above is recalled (the closest analog)."
  (interactive)
  (if (not (helixel-ghostel--prompt-active-p))
      (helixel-ghostel--fallback-edit #'helixel-insert-prevline)
    (ghostel--send-encoded "up" "")
    (ghostel--send-encoded "return" "")
    (helixel-ghostel--sync-render)))


;; Motions (the few that must be prompt-aware)
;;
;; Vanilla-first model: every motion runs the full helixel command
;; (selection bookkeeping, `helixel--pending-sel', visual extension,
;; motion recording all come from the vanilla path), then the shell
;; cursor is driven to the resulting point.  The PTY only transports
;; the cursor; it never implements word/char semantics of its own.
;;
;; Edge clamping: `helixel-ghostel--clamp-point-to-input' keeps point
;; inside the editable input range so a rightward `l'/`w' cannot walk
;; onto a trailing autosuggestion that `goto-input-position' refuses
;; to cross — point and the shell cursor stay in agreement.

(defun helixel-ghostel--input-row-p ()
  "Non-nil when point sits on the live shell input row.
The gate for PTY-routed motions: only there do motions move the shell
cursor.  Off the input row (scrollback, status line) motions degrade
to vanilla helixel buffer movement — never sending up/down arrows to
the shell, which would read as history navigation."
  (and (helixel-ghostel--prompt-active-p)
       (ghostel-point-on-cursor-row-p)))

(defun helixel-ghostel--clamp-point-to-input ()
  "Clamp `point' into the editable input range on the cursor row.
Keeps point from landing on renderer padding or an autosuggestion
after a vanilla motion, where the shell cursor cannot follow."
  (when (ghostel-point-on-cursor-row-p)
    (let ((start (helixel-ghostel--input-start))
          (end (helixel-ghostel--input-end)))
      (when (and start (< (point) start))
        (goto-char start))
      (when (and end (> (point) end))
        (goto-char end)))))

(defun helixel-ghostel--sync-point-to-cursor ()
  "Drive the shell cursor to current `point' after a vanilla motion.
Same-row moves clamp to the input edges (inside
`helixel-ghostel-goto-input-position'); cross-row moves re-anchor from
the terminal cursor's row.  Only meaningful in semi-char mode.

Re-checked AFTER the motion: if `k' or `j' moved point off the cursor
row into the scrollback, there is no shell cursor to drive.  Sending
up or down keys would read as shell history, so the motion stays a
plain buffer move and no PTY bytes are sent."
  (when (and (helixel-ghostel--prompt-active-p)
             (ghostel-point-on-cursor-row-p))
    (helixel-ghostel-goto-input-position (point))))

(defvar-local helixel-ghostel--sel-overlay nil
  "Overlay marking the PTY selection span for visual highlight.
Emacs's region face is unreliable on the ghostel render (the terminal
text face can mask it), so the selection is also painted with an
explicit overlay whose markers follow buffer mutations across redraws.")

(defun helixel-ghostel--clear-selection-overlay ()
  "Remove the selection overlay, if any."
  (when helixel-ghostel--sel-overlay
    (delete-overlay helixel-ghostel--sel-overlay)
    (setq helixel-ghostel--sel-overlay nil)))

(defun helixel-ghostel--update-selection-overlay ()
  "Paint the active selection (mark..point) with an overlay.
Called after a PTY-routed motion; the overlay carries an explicit
`region' face so the highlight survives ghostel redraws regardless of
`mark-active'."
  (helixel-ghostel--clear-selection-overlay)
  (when (and (mark t) (/= (mark t) (point)))
    (setq helixel-ghostel--sel-overlay
          (make-overlay (min (mark t) (point))
                        (max (mark t) (point))
                        (current-buffer) t nil))
    (overlay-put helixel-ghostel--sel-overlay 'face 'region)))

(defun helixel-ghostel--trim-action-mark-region ()
  "Exclude trailing renderer padding from the live action mark-region.
Ghostel paints each row out to the right prompt with spaces; word
motions that extend over trailing whitespace then leave a mark-region
ending at the padding, so `;' group cycling selects that padding and a
following delete backspaces across the rest of the input.  Trim only
the trailing spaces/tabs of the live action's end marker."
  (when helixel--live-action
    (let* ((mr (helixel-action-mark-region helixel--live-action))
           (beg-marker (and (consp mr) (car mr)))
           (end-marker (and (consp mr) (cdr mr))))
      (when (and (markerp beg-marker) (markerp end-marker))
        (let ((beg (marker-position beg-marker))
              (end (marker-position end-marker)))
          (when (and beg end (> end beg))
            (save-excursion
              (goto-char end)
              (skip-chars-backward " \t")
              (let ((trimmed (point)))
                (when (and (> trimmed beg) (< trimmed end))
                  (set-marker end-marker trimmed))))))))))

(defun helixel-ghostel--vanilla-motion (cmd)
  "Run vanilla helixel motion CMD, then sync the shell cursor.
First aligns point to the shell cursor (`ghostel--cursor-char-pos'),
because vanilla motions move Emacs point and the shell cursor only
follows through `helixel-ghostel-goto-input-position'; a stale point
would move from the wrong cell.  The full vanilla body — selection
creation (`mark' at the old point), `helixel--pending-sel'
bookkeeping, count handling — runs unchanged; only the final cursor
transport lands on the PTY.  Off a live prompt CMD runs via
`helixel-ghostel--fallback' with no sync."
  (if (and (helixel-ghostel--prompt-active-p)
           (ghostel-point-on-cursor-row-p))
      (progn
        ;; Point sits on the shell input row: drive the shell cursor.
        (helixel-ghostel--reset-cursor-point)
        (call-interactively cmd)
        (helixel-ghostel--trim-action-mark-region)
        (helixel-ghostel--clamp-point-to-input)
        (helixel-ghostel--sync-point-to-cursor)
        (helixel-ghostel--update-selection-overlay))
    ;; Point roams the scrollback (or no live prompt): degrade to the
    ;; vanilla helixel motion — pure buffer movement, no shell cursor
    ;; transport, no PTY selection.
    (helixel-ghostel--fallback cmd)))

(defun helixel-ghostel-first-non-blank ()
  "Move to the first input character after the prompt.  Covers ^.
Off the input row, degrade to vanilla helixel."
  (interactive)
  (if (helixel-ghostel--input-row-p)
      (ghostel-beginning-of-input-or-line)
    (helixel-ghostel--fallback #'helixel-go-first-nonwhitespace)))

(defun helixel-ghostel-end-of-line ()
  "Move to the last character of typed input on the cursor row.  Covers $.
Like `helixel-go-end-line' but stops before a trailing autosuggestion,
right-aligned prompt, or padding (ghostel paints the whole row, so
vanilla $ would walk into non-typed cells).  Off the cursor row,
unchanged."
  (interactive)
  (if (not (helixel-ghostel--input-row-p))
      (helixel-ghostel--fallback #'helixel-go-end-line)
    (call-interactively #'helixel-go-end-line)
    (helixel-ghostel--clamp-point-to-input)
    (helixel-ghostel--sync-point-to-cursor)))

(defun helixel-ghostel-select-line (&optional count)
  "Select COUNT lines like `helixel-select-line', skipping the prompt.
After the vanilla selection the cursor-row endpoints are clamped to
the typed input (`helixel-ghostel--clamp-selection'), so the highlight
and every operator range leave out the prompt prefix on the left and
the padding, right prompt, or autosuggestion on the right.  Scrollback
rows above the prompt keep their full span.  Off a live prompt this
degrades to the helixel original."
  (interactive "p")
  (if (not (helixel-ghostel--prompt-active-p))
      (helixel-ghostel--fallback #'helixel-select-line)
    (let ((current-prefix-arg count))
      (call-interactively #'helixel-select-line))
    (helixel-ghostel--clamp-selection)
    (helixel-ghostel--update-selection-overlay)))

(defun helixel-ghostel-select-line-up (&optional count)
  "Select COUNT lines upward like `helixel-select-line-up', minus the prompt.
Same clamping as `helixel-ghostel-select-line' (`X'): the cursor-row
endpoints of the vanilla selection move to the typed-input bounds, so
the prompt prefix, padding, right prompt, and autosuggestion stay out
of the highlight and the operator ranges.  Off a live prompt this
degrades to the helixel original."
  (interactive "p")
  (if (not (helixel-ghostel--prompt-active-p))
      (helixel-ghostel--fallback #'helixel-select-line-up)
    (let ((current-prefix-arg count))
      (call-interactively #'helixel-select-line-up))
    (helixel-ghostel--clamp-selection)
    (helixel-ghostel--update-selection-overlay)))

(defun helixel-ghostel-next-line ()
  "Move down a line, but not past the terminal cursor's row.  Covers j.
On the input row, the shell cursor follows via `down'/'up' keys; off
it, degrade to vanilla helixel (never shell history)."
  (interactive)
  (if (not (helixel-ghostel--input-row-p))
      (helixel-ghostel--fallback #'helixel-next-line)
    (let ((cursor-line (and ghostel--cursor-pos
                            (save-excursion
                              (helixel-ghostel--reset-cursor-point)
                              (1- (line-number-at-pos (point) t)))))
          (col (current-column)))
      (condition-case _err
          (call-interactively #'helixel-next-line)
        ((beginning-of-buffer end-of-buffer) nil))
      (when (and cursor-line
                 (> (1- (line-number-at-pos (point) t)) cursor-line))
        (goto-char (point-min))
        (forward-line cursor-line)
        (move-to-column col))
      (helixel-ghostel--clamp-point-to-input)
      (helixel-ghostel--sync-point-to-cursor))))

(defun helixel-ghostel-previous-line ()
  "Move up a line, but not above the scrollback start.  Covers k.
On the input row, the shell cursor follows via `down'/'up' keys; off
it (scrollback browsing), degrade to vanilla helixel so `k' never
reads as shell history."
  (interactive)
  (if (not (helixel-ghostel--input-row-p))
      (helixel-ghostel--fallback #'helixel-previous-line)
    (condition-case _err
        (call-interactively #'helixel-previous-line)
      (beginning-of-buffer nil))
    (helixel-ghostel--clamp-point-to-input)
    (helixel-ghostel--sync-point-to-cursor)))

(defun helixel-ghostel-goto-cursor ()
  "Move point to the live terminal cursor.
Bound to `g c' (helixel's goto map is an internal keymap; a two-key
sequence in this mode's map keeps the binding self-contained)."
  (interactive)
  (if (helixel-ghostel--prompt-active-p)
      (helixel-ghostel--reset-cursor-point)
    (helixel-ghostel--fallback #'helixel-go-end-buffer)))

(defun helixel-ghostel-previous-prompt ()
  "Jump to the previous shell prompt without leaving semi-char.
Ghostel's own command switches input mode by default; while this mode
is active the mode-local `ghostel-prompt-navigation-input-mode' nil
value (see `helixel-ghostel--sync-readonly-switches') keeps semi-char."
  (interactive)
  (cond ((fboundp 'ghostel-previous-prompt)
         (ghostel-previous-prompt))
        (t (user-error "Ghostel-previous-prompt is not available"))))

(defun helixel-ghostel-next-prompt ()
  "Jump to the next shell prompt without leaving semi-char.
See `helixel-ghostel-previous-prompt'."
  (interactive)
  (cond ((fboundp 'ghostel-next-prompt)
         (ghostel-next-prompt))
        (t (user-error "Ghostel-next-prompt is not available"))))

(defun helixel-ghostel-jump-to-match ()
  "Jump to the matching pair over the PTY (%), or helixel fallback."
  (interactive)
  (helixel-ghostel--fallback #'helixel-jump-to-match))

(defun helixel-ghostel-backward-char ()
  "Move left one character over the PTY (h).
Vanilla body first (selection bookkeeping, visual extension); point is
then clamped to the input start — the shell cannot move its cursor
into the prompt, so point must not go there either."
  (interactive)
  (helixel-ghostel--vanilla-motion #'helixel-backward-char))

(defun helixel-ghostel-forward-char ()
  "Move right one character over the PTY (l).
Vanilla body first; point is clamped to the input end so a rightward
move never walks onto a trailing autosuggestion, which the shell
would otherwise accept."
  (interactive)
  (helixel-ghostel--vanilla-motion #'helixel-forward-char))

(defun helixel-ghostel-word-forward ()
  "Move to the next word start, then drive the shell cursor there.  Covers w.
Emacs computes the word boundary on the rendered input (the shell
cursor is tracked in `ghostel--cursor-char-pos' by
`helixel-ghostel-goto-input-position'); the shell cursor is then moved
with left/right keys, which a shell always handles.  tmux control mode
reports no pure cursor moves, so the shell side is driven, never read."
  (interactive)
  (helixel-ghostel--vanilla-motion #'helixel-forward-word-start))

(defun helixel-ghostel-word-backward ()
  "Move to the previous word start, then drive the shell cursor there.
Covers b.  See `helixel-ghostel-word-forward'."
  (interactive)
  (helixel-ghostel--vanilla-motion #'helixel-backward-word-start))

(defun helixel-ghostel-word-end ()
  "Move to the next word end, then drive the shell cursor there.
Covers e.  See `helixel-ghostel-word-forward'."
  (interactive)
  (helixel-ghostel--vanilla-motion #'helixel-forward-word-end))


;; ESC routing: terminal vs helixel

(defvar-local helixel-ghostel--escape-mode nil
  "Buffer-local override for ESC routing.
Initialized from `helixel-ghostel-escape' when the minor mode turns on.
Valid values: `auto', `terminal', `helixel'.")

(defvar helixel-ghostel--escape-hint-shown nil
  "Non-nil after the one-time hint about ESC routing has been shown.")

(defconst helixel-ghostel--escape-modes '(auto terminal helixel)
  "Prefix-argument order (1/2/3) for `helixel-ghostel-toggle-send-escape'.")

(defun helixel-ghostel--escape ()
  "Dispatch insert-state ESC based on `helixel-ghostel--escape-mode'.
Terminal-bound ESC runs through `ghostel--on-user-input'.  Falling back
to helixel exits to normal state (chain end / mc clear / quit semantics
run via the normal-state map's [escape] binding)."
  (interactive)
  (let* ((mode helixel-ghostel--escape-mode)
         (to-terminal (or (eq mode 'terminal)
                          (and (eq mode 'auto)
                               (ghostel-alt-screen-p)))))
    (if to-terminal
        (progn
          (ghostel--on-user-input)
          (ghostel--send-encoded "escape" "")
          (when (and (eq mode 'auto) (not helixel-ghostel--escape-hint-shown))
            (setq helixel-ghostel--escape-hint-shown t)
            (message (substitute-command-keys
                      "ESC sent to the terminal app (alt-screen); \
\\[helixel-ghostel-toggle-send-escape] routes it to helixel instead"))))
      (if (and (helixel-ghostel--line-mode-active-p)
               (/= (marker-position ghostel--line-input-start)
                   (marker-position ghostel--line-input-end)))
          (helixel-ghostel-insert-exit)
        (helixel-enter-normal-state)))))

(defun helixel-ghostel-toggle-send-escape (&optional arg)
  "Toggle or set the ESC routing mode for the current buffer.
Without ARG, toggle: from `auto' switch to whichever mode differs from
auto's current effect (`helixel' while an alt-screen app runs,
`terminal' otherwise); from an explicit mode switch back to `auto'.
With numeric prefix 1/2/3 set `auto'/`terminal'/`helixel'; other prefixes
signal a `user-error'.  The mode is buffer-local; see
`helixel-ghostel-escape' for the default."
  (interactive "P")
  (let ((target
         (cond (arg
                (let ((n (prefix-numeric-value arg)))
                  (or (and (> n 0) (nth (1- n) helixel-ghostel--escape-modes))
                      (user-error
                       "Invalid prefix %d; use 1 (auto), 2 (terminal), \
or 3 (helixel)" n))))
               ((eq helixel-ghostel--escape-mode 'auto)
                (if (ghostel-alt-screen-p) 'helixel 'terminal))
               (t 'auto))))
    (setq helixel-ghostel--escape-mode target)
    (if (eq target 'auto)
        (message "helixel-ghostel ESC mode: auto (now → %s)"
                 (if (ghostel-alt-screen-p) 'terminal 'helixel))
      (message "helixel-ghostel ESC mode: %s" target))))

(defun helixel-ghostel-force-normal-state ()
  "Switch to helixel normal state once, without changing ESC routing.
Bound to `C-c <escape>' for GUI frames; on a tty it needs the kitty
keyboard protocol via kkp.el."
  (interactive)
  (helixel-enter-normal-state))

(defun helixel-ghostel-quit-or-normal ()
  "Exit helixel insert state, or run helixel's normal-state escape.
A helper for buffers where helixel normal state's [escape] binding is
shadowed: in normal state delegate to `helixel-normal-escape'."
  (interactive)
  (if (helixel-insert-state-p)
      (helixel-enter-normal-state)
    (helixel-normal-escape)))

(defun helixel-ghostel--fallback-key (keys)
  "Run KEYS's binding with `helixel-ghostel-mode-map' ignored.
Used by insert-state passthrough commands: when the terminal is not
live (or the current helixel state is not insert), re-dispatch the
key as it would bind without this mode.  Looking up with the mode map
removed prevents a passthrough command from re-invoking itself
through its own mode-map binding."
  (let ((minor-mode-map-alist
         (assq-delete-all 'helixel-ghostel-mode minor-mode-map-alist)))
    (when-let* ((cmd (key-binding keys)))
      (when (commandp cmd)
        (call-interactively cmd)))))

(defun helixel-ghostel--insert-passthrough-live-p ()
  "Return non-nil when insert-state keys should reach the terminal.
Insert-state passthrough only makes sense while helixel is in insert
state AND a live semi-char terminal can take the keys; in normal /
visual / motion state the key falls back to the underlying binding.

An in-flight Lisp input-method composition (`quail-translating' /
`quail-converting') takes precedence: candidate-navigation keys must reach
the input method (ctrl-p, ctrl-n, space, digits), not the PTY, or CJK
input breaks.  A merely ACTIVE input method (rimel with
`current-input-method' set, not composing) does NOT claim these keys:
composition runs synchronously inside `input-method-function', before
any command is dispatched, so these commands never run mid-composition
anyway — and yielding every ctrl key to the shell would break
readline/rime interplay (`C-r' history search etc.) whenever Chinese
mode is on but idle."
  (and (helixel-ghostel--terminal-live-p)
       (helixel-insert-state-p)
       (not (or (bound-and-true-p quail-translating)
                (bound-and-true-p quail-converting)))))

(defun helixel-ghostel--dispatch-closer-ctrl (key)
  "Re-dispatch the ctrl key KEY through the closer minor-mode binding.
Called only when `helixel-ghostel--closer-ctrl-mode-p' returned
non-nil, so the stripped-alist lookup resolves to that binding — the
tmux pane prefix installed by `ghostel-tmux-pane-mode'.  A keymap
binding (the pane prefix map) is entered via `set-transient-map' so
the NEXT key resolves inside it: prefix twice sends the prefix byte,
prefix + s switches session — tmux semantics.  A command binding
runs interactively."
  (let ((minor-mode-map-alist
         (seq-filter (lambda (entry)
                       (not (or (eq (car entry) 'helixel-ghostel-mode)
                                (memq (car entry)
                                      (mapcar #'cdr helixel-state-alist)))))
                     minor-mode-map-alist))
        (cmd (key-binding (kbd (concat "C-" key)))))
    (cond
     ((keymapp cmd) (set-transient-map cmd))
     ((commandp cmd) (call-interactively cmd)))))

(defun helixel-ghostel--closer-ctrl-mode-p (key)
  "Return non-nil when a minor mode binds the ctrl key KEY closer.
The passthrough sends raw ctrl bytes, but a minor mode binding that
sits CLOSER to the buffer than `helixel-ghostel-mode-map' must win
instead.  Scans `minor-mode-map-alist' directly — global/local
bindings are deliberately ignored, they are FARTHER than the
passthrough map, so a raw ctrl byte wins there (readline keys must
reach the shell even though the global map binds them).  Helixel's
own maps are skipped: the mode map would only find the passthrough
command itself, and the state maps are the claimers being overridden.
This sees minor modes such as `ghostel-tmux-pane-mode' whose
`ghostel-tmux-prefix-key' binding is the tmux prefix."
  (let ((keys (kbd (concat "C-" key)))
        (state-modes (mapcar #'cdr helixel-state-alist))
        hit)
    (dolist (entry minor-mode-map-alist)
      (unless (or hit
                  (eq (car entry) 'helixel-ghostel-mode)
                  (memq (car entry) state-modes))
        (let ((cmd (lookup-key (cdr entry) keys)))
          (when (and cmd (not (integerp cmd)))
            (setq hit t)))))
    hit))

(defun helixel-ghostel--insert-ctrl-passthrough (key)
  "Send the ctrl key KEY to the terminal PTY, else fall back to helixel.
Keys that readline/zle bind but helixel's insert map claims (kill
line, delete word, ...) must reach the shell in insert state.
A key with a closer minor-mode binding — notably the tmux pane
prefix (`ghostel-tmux-prefix-key') installed by
`ghostel-tmux-pane-mode' — is NOT sent raw: the PTY sees raw control
bytes through the bridge, so re-sending it would just type into the
shell.  Instead the key's own binding is resolved with the
helixel-ghostel maps out of the way and the tmux prefix map is
entered transiently on the next key."
  (cond
   ;; A closer minor-mode binding (the tmux pane prefix C-t installed
   ;; by `ghostel-tmux-pane-mode') outranks raw passthrough: re-dispatch
   ;; the key with the helixel maps stripped so that binding wins —
   ;; the prefix map is entered transiently, and the next key resolves
   ;; inside it (C-t C-t sends the prefix byte, C-t s switches session).
   ((and (helixel-ghostel--insert-passthrough-live-p)
         (helixel-ghostel--closer-ctrl-mode-p key))
    (helixel-ghostel--dispatch-closer-ctrl key))
   ((helixel-ghostel--insert-passthrough-live-p)
    (ghostel--on-user-input)
    (ghostel--send-encoded key "ctrl"))
   (t
    (helixel-ghostel--fallback-key (kbd (concat "C-" key))))))

(eval-and-compile
  (defconst helixel-ghostel--ctrl-passthrough-keys
    '("a" "b" "d" "e" "f" "k" "l" "n" "o" "p" "q" "r" "s" "t" "u" "v" "w" "y")
    "Ctrl+key combinations to pass through to the terminal in insert state.
These have standard readline/zle bindings that helixel's insert-state
commands would otherwise shadow.  Mirrors vterm's set but leaves `C-z'
to helixel, keeping `helixel-emacs-state'-like behavior reachable."))

(eval-and-compile
  (defconst helixel-ghostel--insert-bound-keys
    '("<backspace>" "<delete>" "<return>" "<tab>"
      "<up>" "<down>" "<left>" "<right>" "<home>" "<end>" "<prior>" "<next>")
    "Functional keys helixel's insert map binds to buffer editing.
Rebound in `helixel-ghostel-mode-map' to forward the key to the
terminal while a live shell prompt takes input.  `<escape>' is NOT
here: it has its own dispatch (`helixel-ghostel--escape') honoring
`helixel-ghostel-escape-mode'."))

(defun helixel-ghostel--forward-key (key-name)
  "Forward the current functional key event to the terminal as KEY-NAME.
Fallback: re-dispatch the key as it binds without this mode (the
helixel insert-state binding or the underlying global binding)."
  (if (helixel-ghostel--insert-passthrough-live-p)
      (progn
        (ghostel--on-user-input)
        (ghostel--send-encoded key-name ""))
    (helixel-ghostel--fallback-key (this-command-keys-vector))))

(defmacro helixel-ghostel--define-forwarders ()
  "Define per-key forwarder commands.
Each defun forwards one functional key (`<backspace>', `<up>', …) to
the terminal in insert state; outside a live terminal, the helixel
insert-state binding for the same key runs instead."
  `(progn
     ,@(mapcar
        (lambda (key)
          (let* ((base (string-remove-prefix "<"
                        (string-remove-suffix ">" key)))
                 (name (intern (format "helixel-ghostel--forward-%s"
                                       base))))
            `(defun ,name ()
               ,(format "Forward `%s' to the terminal, or fall back to
helixel's insert-state binding for the same key." key)
               (interactive)
               (helixel-ghostel--forward-key ,base))))
        helixel-ghostel--insert-bound-keys)))

(helixel-ghostel--define-forwarders)

(defun helixel-ghostel--insert-forwarders ()
  "Return the (KEY . COMMAND) entries for insert-state forwarders."
  (mapcar (lambda (key)
            (cons (kbd key)
                  (intern (format "helixel-ghostel--forward-%s"
                                  (string-remove-prefix
                                   "<" (string-remove-suffix ">" key))))))
          helixel-ghostel--insert-bound-keys))

(defmacro helixel-ghostel--define-ctrl-passthroughs ()
  "Define per-key ctrl passthrough commands for insert state.
Each defun sends one C-<letter> to the terminal while a live shell
prompt takes input; outside it, the buffer-local/global binding for
the same key runs instead."
  `(progn
     ,@(mapcar
        (lambda (key)
          (let ((name (intern (format "helixel-ghostel--passthrough-ctrl-%s"
                                      key))))
            `(defun ,name ()
               ,(format "Send C-%s to the terminal, or fall back to
helixel's insert-state binding for the same key." key)
               (interactive)
               (helixel-ghostel--insert-ctrl-passthrough ,key))))
        helixel-ghostel--ctrl-passthrough-keys)))

(helixel-ghostel--define-ctrl-passthroughs)

(defun helixel-ghostel--ctrl-passthroughs ()
  "Return the (KEY . COMMAND) entries for insert-state ctrl passthrough."
  (mapcar (lambda (key)
            (cons (kbd (concat "C-" key))
                  (intern (format "helixel-ghostel--passthrough-ctrl-%s"
                                  key))))
          helixel-ghostel--ctrl-passthrough-keys))


;; Keymap

(defvar helixel-ghostel-mode-map (make-sparse-keymap)
  "Keymap for `helixel-ghostel-mode'.
Bindings for normal-state editing commands and insert-state passthrough
are installed via `define-key'.  Remap entries intercept the helixel
command names, so user remappings of helixel commands do not leak into
ghostel buffers.")

(defun helixel-ghostel--define-bindings ()
  "Populate `helixel-ghostel-mode-map'."
  ;; Editing operators in normal state.  Remap bindings remap the
  ;; helixel-* command (not literal keys) so helixel's own key bindings
  ;; flow through to our PTY variants.
  (define-key helixel-ghostel-mode-map [remap helixel-kill]
               #'helixel-ghostel-kill)
  (define-key helixel-ghostel-mode-map [remap helixel-delete]
               #'helixel-ghostel-delete)
  (define-key helixel-ghostel-mode-map
              [remap helixel-delete-backward-char]
              #'helixel-ghostel-delete-backward-char)
  (define-key helixel-ghostel-mode-map
              [remap helixel-delete-backward-word]
              #'helixel-ghostel-delete-backward-word)
  (define-key helixel-ghostel-mode-map [remap helixel-change]
               #'helixel-ghostel-change)
  (define-key helixel-ghostel-mode-map [remap helixel-replace-char]
               #'helixel-ghostel-replace-char)
  (define-key helixel-ghostel-mode-map [remap helixel-change-noyank]
               #'helixel-ghostel-change-noyank)
  (define-key helixel-ghostel-mode-map [remap helixel-replace]
               #'helixel-ghostel-replace)
  (define-key helixel-ghostel-mode-map [remap helixel-kill-ring-save]
               #'helixel-ghostel-kill-ring-save)
  (define-key helixel-ghostel-mode-map [remap helixel-indent-left]
               #'helixel-ghostel-indent-left)
  (define-key helixel-ghostel-mode-map [remap helixel-indent-right]
               #'helixel-ghostel-indent-right)
  (define-key helixel-ghostel-mode-map [remap helixel-toggle-case]
               #'helixel-ghostel-toggle-case)
  (define-key helixel-ghostel-mode-map [remap helixel-join-lines]
               #'helixel-ghostel-join-lines)
  (define-key helixel-ghostel-mode-map [remap helixel-comment-toggle]
               #'helixel-ghostel-comment-toggle)
  (define-key helixel-ghostel-mode-map [remap helixel-fill]
               #'helixel-ghostel-fill)
  (define-key helixel-ghostel-mode-map [remap helixel-shell-command]
               #'helixel-ghostel-shell-command)
  (define-key helixel-ghostel-mode-map [remap helixel-swap]
               #'helixel-ghostel-swap)
  (define-key helixel-ghostel-mode-map [remap helixel-yank-pop]
               #'helixel-ghostel-yank-pop)
  (define-key helixel-ghostel-mode-map [remap helixel-yank]
               #'helixel-ghostel-yank)
  (define-key helixel-ghostel-mode-map [remap helixel-yank-before]
               #'helixel-ghostel-yank-before)
  (define-key helixel-ghostel-mode-map [remap undo]
               #'helixel-ghostel-undo)
  (define-key helixel-ghostel-mode-map [remap undo-redo]
               #'helixel-ghostel-redo)
  (define-key helixel-ghostel-mode-map [remap helixel-insert-newline]
               #'helixel-ghostel-open-line-below)
  (define-key helixel-ghostel-mode-map [remap helixel-insert-prevline]
               #'helixel-ghostel-open-line-above)
  ;; Insert entry: normal-state only (i a I A).
  (define-key helixel-ghostel-mode-map [remap helixel-insert]
               #'helixel-ghostel-insert)
  (define-key helixel-ghostel-mode-map [remap helixel-insert-after]
               #'helixel-ghostel-append)
  (define-key helixel-ghostel-mode-map
              [remap helixel-insert-beginning-line]
              #'helixel-ghostel-insert-line)
  (define-key helixel-ghostel-mode-map
              [remap helixel-insert-after-end-line]
              #'helixel-ghostel-append-line)
  ;; Motions with PTY awareness.
  (define-key helixel-ghostel-mode-map [remap helixel-next-line]
               #'helixel-ghostel-next-line)
  (define-key helixel-ghostel-mode-map [remap helixel-previous-line]
               #'helixel-ghostel-previous-line)
  (define-key helixel-ghostel-mode-map [remap helixel-go-end-line]
               #'helixel-ghostel-end-of-line)
  (define-key helixel-ghostel-mode-map
              [remap helixel-go-first-nonwhitespace]
              #'helixel-ghostel-first-non-blank)
  (define-key helixel-ghostel-mode-map [remap helixel-forward-char]
               #'helixel-ghostel-forward-char)
  (define-key helixel-ghostel-mode-map [remap helixel-backward-char]
               #'helixel-ghostel-backward-char)
  (define-key helixel-ghostel-mode-map [remap helixel-forward-word-start]
               #'helixel-ghostel-word-forward)
  (define-key helixel-ghostel-mode-map
              [remap helixel-backward-word-start]
              #'helixel-ghostel-word-backward)
  (define-key helixel-ghostel-mode-map [remap helixel-forward-word-end]
               #'helixel-ghostel-word-end)
  ;; `x' / `X' line selections: clamp the cursor-row endpoints to the
  ;; typed input, so the highlight skips the prompt prefix on the left
  ;; and padding / right prompt / autosuggestion on the right.
  (define-key helixel-ghostel-mode-map [remap helixel-select-line]
               #'helixel-ghostel-select-line)
  (define-key helixel-ghostel-mode-map [remap helixel-select-line-up]
               #'helixel-ghostel-select-line-up)
  ;; `gc' / `[[' / `]]' are NORMAL-state keys: binding them in the
  ;; always-active mode map would turn `g' and `[' into prefix keys in
  ;; insert state and eat typed characters.  They go through
  ;; `helixel-define-key' into the ghostel-mode normal-state map
  ;; instead, so they only apply while helixel is in normal state.
  ;; Unbind any legacy copies so a plain `load-file' over an already
  ;; running session also clears them (define-key only adds).
  ;; ESC: dispatch in insert state (terminal vs helixel), normal-state
  ;; escape semantics otherwise.  A minor map outranks ghostel's local
  ;; semi-char map, so this binding intercepts ghostel's <escape>.
  (define-key helixel-ghostel-mode-map (kbd "<escape>")
              #'helixel-ghostel--escape)
  (define-key helixel-ghostel-mode-map (kbd "C-c <escape>")
              #'helixel-ghostel-force-normal-state)
  (define-key helixel-ghostel-mode-map (kbd "C-c C-r")
              #'helixel-ghostel-toggle-send-escape)
  ;; Insert-state functional keys: helixel's insert map edits the buffer
  ;; (escape exits, backspace deletes, arrows move point).  On a live
  ;; prompt those edits must go to the shell instead.
  (dolist (entry (helixel-ghostel--insert-forwarders))
    (define-key helixel-ghostel-mode-map (car entry) (cdr entry)))
  ;; Insert-state ctrl passthrough: readline/zle keys.
  (dolist (entry (helixel-ghostel--ctrl-passthroughs))
    (define-key helixel-ghostel-mode-map (car entry) (cdr entry))))

(helixel-ghostel--define-bindings)

;; Normal-state-only bindings: `gc', `[[', `]]'.  Binding these in the
;; mode map would shadow `g' / `[' in insert state (prefix keys), so
;; they live in the helixel normal-state map, activated only when the
;; buffer is in normal state AND is a ghostel buffer.
;; Clear any stale mode-map copies from an older load.
(define-key helixel-ghostel-mode-map "g" nil)
(define-key helixel-ghostel-mode-map "[" nil)
(define-key helixel-ghostel-mode-map "]" nil)
(helixel-define-key 'normal "gc" #'helixel-ghostel-goto-cursor 'ghostel-mode)
(helixel-define-key 'normal "[[" #'helixel-ghostel-previous-prompt 'ghostel-mode)
(helixel-define-key 'normal "]]" #'helixel-ghostel-next-prompt 'ghostel-mode)

;; The `helixel-insert-exit' remap lets line mode's RET and insert
;; escape paths route through `helixel-ghostel-insert-exit'.
(define-key helixel-ghostel-mode-map
            [remap helixel-insert-exit] #'helixel-ghostel-insert-exit)


;; Word boundaries

(defvar-local helixel-ghostel--saved-syntax-table nil
  "Syntax table current before the helixel table replaced it.
Non-nil only while `helixel-ghostel-syntax-table' is installed in this
buffer.")

(defun helixel-ghostel--install-word-boundaries ()
  "Realize and install `helixel-ghostel-syntax-table' in the current buffer.
No-op outside `ghostel-mode' buffers, when `helixel-ghostel-word-boundaries'
is nil, or when the table is already installed."
  (let ((boundaries (default-value 'helixel-ghostel-word-boundaries)))
    (when (and (derived-mode-p 'ghostel-mode)
               (stringp boundaries)
               (not helixel-ghostel--saved-syntax-table))
      (ghostel--realize-word-boundaries
       helixel-ghostel-syntax-table boundaries)
      (setq helixel-ghostel--saved-syntax-table (syntax-table))
      (set-syntax-table helixel-ghostel-syntax-table))))

(defun helixel-ghostel--restore-word-boundaries ()
  "Restore the syntax table that was current before the helixel table."
  (when helixel-ghostel--saved-syntax-table
    (set-syntax-table helixel-ghostel--saved-syntax-table)
    (setq helixel-ghostel--saved-syntax-table nil)))

(defun helixel-ghostel--any-active-elsewhere-p (except-buffer)
  "Return non-nil if any buffer but EXCEPT-BUFFER is helixel-ghostel.
Checks `helixel-ghostel-mode' across all buffers; decides whether the
global advice can be removed on the last disable."
  (catch 'found
    (dolist (b (buffer-list))
      (when (and (not (eq b except-buffer))
                 (buffer-local-value 'helixel-ghostel-mode b))
        (throw 'found t)))))

(defvar-local helixel-ghostel--forwarding-owned nil
  "Non-nil while helixel-ghostel owns the buffer-local value.
When set, `ghostel--inhibit-insert-forwarding' was installed by this
mode and insert-state sync may release it.  External owners exist:
`ghostel-compile' installs a compilation-style barrier through the
same variable, and insert-state sync must NOT clear a flag this mode
does not own — a ghostel-compile buffer stays read-only in insert
state, which is correct there (no live shell prompt is typed into).")

(defun helixel-ghostel--sync-forwarding ()
  "Sync `ghostel--inhibit-insert-forwarding' with the helixel state.
State-scoped: every helixel state except insert owns buffer edits —
normal/visual operators, textobj pending selections, replay — so
ghostel's after-change insert forwarding stays suppressed there.
Insert state keeps vanilla ghostel behavior — forwarding live,
`buffer-read-only' nil — which is what lets input methods compose:
quail and rimel both refuse translation in a read-only buffer, so a
permanently read-only semi-char buffer kills CJK input entirely.
No-op outside `ghostel-mode'.  Buffer-local; restored on mode exit."
  (when (and (boundp 'ghostel--inhibit-insert-forwarding)
             (derived-mode-p 'ghostel-mode))
    (let ((insert-p (and (boundp 'helixel--current-state)
                         (eq helixel--current-state 'insert))))
      (cond
       ;; Helixel owns the flag and insert state started: release it so
       ;; vanilla ghostel semantics (forwarding live, barrier off) hold.
       ((and insert-p helixel-ghostel--forwarding-owned)
        (kill-local-variable 'ghostel--inhibit-insert-forwarding)
        (setq helixel-ghostel--forwarding-owned nil))
       ;; Non-insert state: helixel operators own buffer edits — take
       ;; ownership and suppress forwarding.
       ((not insert-p)
        (setq-local ghostel--inhibit-insert-forwarding t)
        (setq helixel-ghostel--forwarding-owned t))
       ;; Insert state with an external owner (e.g. `ghostel-compile'):
       ;; leave the flag alone — a compilation-style buffer stays
       ;; read-only in insert state, which is correct there.
       (t)))
    ;; Forwarding availability decides `buffer-read-only' — re-sync so
    ;; the barrier follows the state transition.
    (ghostel--sync-read-only)))

(defun helixel-ghostel--restore-foreign-edit-forwarding ()
  "Restore `ghostel--inhibit-insert-forwarding' to the default.
Runs on mode exit; vanilla ghostel semantics (forwarding per input mode)
resume, so re-sync the read-only barrier too."
  (kill-local-variable 'ghostel--inhibit-insert-forwarding)
  (setq helixel-ghostel--forwarding-owned nil)
  (ghostel--sync-read-only))


;; Minor mode

;;;###autoload
(define-minor-mode helixel-ghostel-mode
  "Minor mode for Helixel integration in ghostel terminal buffers.
Binds helixel operators to terminal-aware variants and keeps point
aligned with the terminal cursor across helixel state transitions.

Enabling installs global advice while any buffer has the mode enabled."
  :lighter nil
  :keymap helixel-ghostel-mode-map
  (if helixel-ghostel-mode
      (progn
        ;; Re-register the keymap on every enable: `define-minor-mode's
        ;; own registration can be dropped when the file is loaded
        ;; through a path that skips the top-level form, and a stale
        ;; `.elc' hides the fallback at the bottom of the file.  This is
        ;; idempotent (add-minor-mode dedupes by toggle).
        (add-minor-mode 'helixel-ghostel-mode nil helixel-ghostel-mode-map)
        (setq helixel-ghostel--escape-mode helixel-ghostel-escape)
        ;; Visual and motion states keep the values of the state they
        ;; were entered from.
        (add-hook 'helixel-state-change-hook
                  #'helixel-ghostel--on-state-change nil t)
        (helixel-ghostel--sync-readonly-switches)
        (helixel-ghostel--install-word-boundaries)
        (add-hook 'ghostel-readonly-enter-hook
                  #'helixel-ghostel--readonly-enter nil t)
        ;; Let normal/visual-state navigation roam point off the live
        ;; cursor without the per-redraw anchor snapping it back.
        ;; Late, so that another function's full veto wins over
        ;; `keep-point'.
        (add-hook 'ghostel-inhibit-anchor-functions
                  #'helixel-ghostel--anchor-inhibit 90 t)
        (advice-add 'ghostel--redraw-now :around
                    #'helixel-ghostel--around-redraw)
        (advice-add 'ghostel--leave-input-mode :after
                    #'helixel-ghostel--after-leave-input-mode)
        (helixel-ghostel--stop-terminal-blink)
        ;; If helixel's global mode is off, this buffer still wants a
        ;; helixel state (the `ghostel-mode' default, insert) so the
        ;; PTY routing stays reachable through i / a / I / A.
        (unless (and (boundp 'helixel--current-state)
                     helixel--current-state
                     (assq helixel--current-state helixel-state-alist)
                     (symbol-value
                      (cdr (assq helixel--current-state
                                 helixel-state-alist))))
          (let ((state (helixel--default-state-for-buffer)))
            (setq-local helixel--current-state state)
            (funcall (alist-get state helixel-state-alist) 1)))
        ;; State-scoped insert-forwarding suppression.  AFTER the
        ;; default state is established: `helixel--switch-state' inside
        ;; the funcall above fires `helixel-state-change-hook', but
        ;; this first entry runs the sync here so the flag always
        ;; matches the state the buffer starts in.
        (helixel-ghostel--sync-forwarding)
        (helixel-ghostel--sync-local-map)
        ;; Helixel caches active keymaps per buffer.
        (helixel--refresh-overriding-maps))
    (remove-hook 'helixel-state-change-hook
                 #'helixel-ghostel--on-state-change t)
    (remove-hook 'ghostel-inhibit-anchor-functions
                 #'helixel-ghostel--anchor-inhibit t)
    (remove-hook 'ghostel-readonly-enter-hook
                 #'helixel-ghostel--readonly-enter t)
    (helixel-ghostel--restore-local-map)
    (helixel-ghostel--restore-word-boundaries)
    (kill-local-variable 'helixel-ghostel--saved-syntax-table)
    (helixel-ghostel--restore-foreign-edit-forwarding)
    (kill-local-variable 'ghostel-prompt-navigation-input-mode)
    (kill-local-variable 'ghostel-point-leave-input-mode)
    (unless (helixel-ghostel--any-active-elsewhere-p (current-buffer))
      (advice-remove 'ghostel--leave-input-mode
                     #'helixel-ghostel--after-leave-input-mode)
      (advice-remove 'ghostel--redraw-now #'helixel-ghostel--around-redraw))))

;; Ensure the mode keymap stays registered in `minor-mode-map-alist'.
;; A plain `load-file' over a running session re-runs
;; `define-minor-mode' whose `add-minor-mode' registration can be lost
;; by later refreshes; without it, every `[remap helixel-*]' entry in
;; the mode map silently stops applying and operators fall through to
;; the vanilla helixel commands (read-only errors on the PTY grid).
;; `add-minor-mode' dedupes by the toggle symbol, so this is idempotent.
(add-minor-mode 'helixel-ghostel-mode nil helixel-ghostel-mode-map)

(provide 'helixel-ghostel)
;;; helixel-ghostel.el ends here
