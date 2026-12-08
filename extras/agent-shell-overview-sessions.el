;;; agent-shell-overview-sessions.el --- Saved and shelved agent-shell sessions -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Frédéric Jolliton

;; Author: Frédéric Jolliton
;; Maintainer: Frédéric Jolliton
;; URL: https://github.com/fjolliton/agent-shell-overview
;; Version: 0.1.0
;; Package-Requires: ((emacs "30.1") (agent-shell-overview "0.1.0"))
;; Keywords: tools, convenience
;; SPDX-License-Identifier: GPL-3.0-or-later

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

;; `agent-shell-overview-sessions-mode' keeps the agent-shell sessions
;; of each Emacs across restarts, and lets a session be shelved: its
;; shell is killed, and the session waits in the overview to be resumed.
;;
;; - Each Emacs saves its open and shelved sessions to a file of its
;;   own in `agent-shell-overview-sessions-directory', whenever they
;;   change and when Emacs exits.
;; - `agent-shell-overview-sessions-restore' lists the sessions an
;;   exited Emacs saved, each with an action: restore it, restore it
;;   muted (park), shelve it, drop it, or leave it for later.
;;   `agent-shell-overview-sessions-restore-at-startup' offers that list
;;   when Emacs starts.
;; - `Z' in the overview, `agent-shell-overview-sessions-shelve', shelves
;;   the shell of the row at point.  A shelved session is a row of the
;;   Parked group: RET resumes it, `k' forgets it, `T' sets its topic,
;;   and previewing it shows its latest transcript.
;;
;; A saved session is a plist.  The module saves the keys any agent has:
;; :directory, :session-id, :title, :started, :activity, :agent, :muted,
;; :topic and :shelved.  A configuration saves more of its own with
;; `agent-shell-overview-sessions-save-functions', gets them back with
;; `agent-shell-overview-sessions-resume-functions', and picks the agent
;; config resuming a session with
;; `agent-shell-overview-sessions-config-function'.  Keys the module
;; does not know are kept as they are.
;;
;; To enable it, with this file in the extras directory of the package:
;;
;;   (add-to-list 'load-path "/path/to/agent-shell-overview/extras")
;;   (require 'agent-shell-overview-sessions)
;;   (agent-shell-overview-sessions-mode 1)

;;; Code:

(require 'agent-shell-overview)
(require 'cl-lib)
(require 'easymenu)
(require 'map)
(require 'seq)
(require 'subr-x)
(require 'tabulated-list)

(defvar agent-shell--state)
(defvar agent-shell-overview-sessions-mode)
(defvar agent-shell--pending-directory-cleanup)
(declare-function agent-shell--set-session-title "agent-shell")
(declare-function markdown-mode "markdown-mode")

;;;; Customization

(defgroup agent-shell-overview-sessions nil
  "Saved and shelved agent shell sessions."
  :group 'agent-shell-overview
  :prefix "agent-shell-overview-sessions-")

(defcustom agent-shell-overview-sessions-directory
  (locate-user-emacs-file "agent-shell-sessions/")
  "Directory holding one file of agent shell sessions per Emacs.
Each Emacs saves its sessions to its own file there, named PID-START.eld
after its pid and the time it started: its open sessions, then those it
shelved, see `agent-shell-overview-sessions-save'.
`agent-shell-overview-sessions-restore' offers the sessions of the
Emacs that have exited."
  :type 'directory)

(defcustom agent-shell-overview-sessions-restore-at-startup nil
  "Non-nil to offer the sessions of an exited Emacs when Emacs starts.
The list of `agent-shell-overview-sessions-restore' is then shown once,
at the end of startup, or when `agent-shell-overview-sessions-mode' is
first enabled if that is later; a daemon shows it in its first frame.
Nothing shows when there is no session to restore."
  :type 'boolean)

(defcustom agent-shell-overview-sessions-config-function
  #'agent-shell-overview-sessions-default-config
  "Function returning the agent config to resume a saved session with.
It is called with the session plist, in the directory of the session,
and returns an agent config, as `agent-shell-start' takes, or nil when
there is none, which leaves the session as it is with a user error.  The
default, `agent-shell-overview-sessions-default-config', finds the
config whose identifier is the :agent of the session.  A function of
its own can call it, then adjust the config, for instance to start with
the model the session saved."
  :type 'function)

(defcustom agent-shell-overview-sessions-transcript-directory-function
  #'agent-shell-overview-sessions-transcript-directory
  "Function returning the directory of the transcripts of a session.
It is called with the directory of the session, and returns the
directory holding its transcripts, or nil when there is none.  Previewing
a shelved session in the overview shows its latest transcript found
there, see `agent-shell-overview-sessions-latest-transcript'."
  :type 'function)

(defcustom agent-shell-overview-sessions-restore-columns nil
  "Columns of the list of sessions to restore, after their name.
Each is (TITLE WIDTH FUNCTION . PROPERTIES), as a column of
`tabulated-list-format': TITLE is its title, WIDTH its width and
PROPERTIES its properties, such as `:right-align'.  FUNCTION is called
with a session plist, and returns the text of its cell, a string."
  :type '(repeat (cons (string :tag "Title")
                       (cons (natnum :tag "Width")
                             (cons (function :tag "Function")
                                   (plist :tag "Properties"))))))

;;;; Extension points

(defvar agent-shell-overview-sessions-save-functions nil
  "Functions adding keys of their own to the saved session of an agent shell.
Each is called with the shell buffer current and as its argument, and
returns a plist, or nil.  Its keys and values are merged into the
session plist, in the order of the functions, over the keys the module
saves itself, see `agent-shell-overview-sessions-session'.  A key the
functions do not return keeps the value of the session the shell
resumed, see `agent-shell-overview-sessions-resumed': to clear such a
key, return it with nil.  A key whose value is nil is not written.
The values must print readably.  An error in a function is shown as a
message, and the next functions still run.")

(defvar agent-shell-overview-sessions-resume-functions nil
  "Functions run in an agent shell resuming a saved session.
Each is called with the session plist, the new shell buffer current,
from `agent-shell-mode-hook', after the shell has the title, start time,
last activity, mute state and topic of the session.  A function gets
back there the keys it saved, see
`agent-shell-overview-sessions-save-functions'; it must check their
values, as the sessions files may be edited by hand.  The functions run
for a session restored or unshelved, and for a session resumed in this
Emacs after its shell was killed, as by `agent-shell-reload', with the
session as it was saved when that shell was killed.  An error in a
function is shown as a message, and the next functions still run.")

;;;; Internal state

(defvar agent-shell-overview-sessions--own-name nil
  "Name of the sessions file of this Emacs, PID-START.eld, once computed.")

(defvar agent-shell-overview-sessions--shelved nil
  "Session plists of the sessions this Emacs shelved, oldest shelved first.
A shelved session is one whose shell was killed to be resumed later, see
`agent-shell-overview-sessions-shelve'.  Its :shelved is the time it was
shelved, in integer seconds.  The sessions file of this Emacs holds them
after its open sessions.")

(defvar agent-shell-overview-sessions--closed (make-hash-table :test #'equal)
  "Session plists of the shells killed in this Emacs, by session id.
Each is the session of a shell as it was when the shell was killed.  A
new shell resuming the same session gets it back, see
`agent-shell-overview-sessions--setup'.")

(defvar agent-shell-overview-sessions--resuming nil
  "Session plist the agent shell being started resumes, or nil.
It is bound around `agent-shell-start' by
`agent-shell-overview-sessions-start', and taken by the
`agent-shell-mode-hook' of the new shell.")

(defvar agent-shell-overview-sessions--leaving nil
  "Agent shell being killed, which the saved sessions leave out.")

(defvar agent-shell-overview-sessions--offered nil
  "Non-nil once the sessions to restore were offered at startup.")

(defvar-local agent-shell-overview-sessions-started nil
  "Time the session of this agent shell started, in integer seconds, or nil.
A new shell gets the time it starts; a resumed session keeps the time it
first started, which the saved sessions hold as :started.  The `age'
sort of the overview follows it, oldest first, see
`agent-shell-overview-start-time-function'.  See
`agent-shell-overview-sessions-set-started'.")

(defvar-local agent-shell-overview-sessions-resumed nil
  "Saved session plist this agent shell resumed, or nil.
Its keys that the shell does not save itself are saved again with the
shell, see `agent-shell-overview-sessions-save-functions'.")

(defvar-local agent-shell-overview-sessions--subscriptions nil
  "Event subscriptions of this agent shell, see `agent-shell-subscribe-to'.")

;;;; Sessions

(defun agent-shell-overview-sessions--shell-p (buffer)
  "Return non-nil if BUFFER is a live agent shell."
  (and (buffer-live-p buffer)
       (with-current-buffer buffer (derived-mode-p 'agent-shell-mode))))

(defun agent-shell-overview-sessions-session-id (buffer)
  "Return the session id of agent shell BUFFER, or nil while it has none.
A resumed shell still connecting has the id it was asked to resume."
  (or (ignore-errors (agent-shell-session-id :shell-buffer buffer))
      ;; `agent-shell--state' and `:resume-session-id' are internal to
      ;; agent-shell.
      (ignore-errors
        (map-elt (buffer-local-value 'agent-shell--state buffer) :resume-session-id))))

(defun agent-shell-overview-sessions--activity (buffer)
  "Return the time of the last activity of agent shell BUFFER, or nil.
The time is in integer seconds.  It is that of
`agent-shell-last-activity-time' when the overview knows it, see
`agent-shell-overview-activity-known-p', else the time the shell was
restored with, `agent-shell-overview-restored-time'."
  (when-let* ((time (if (agent-shell-overview-activity-known-p buffer)
                        (ignore-errors
                          (agent-shell-last-activity-time :shell-buffer buffer))
                      (buffer-local-value 'agent-shell-overview-restored-time buffer))))
    (time-convert time 'integer)))

(defun agent-shell-overview-sessions--merge (session plist)
  "Return SESSION with the keys and values of PLIST put in it.
SESSION is not modified."
  (let ((session (copy-sequence session)))
    (while plist
      (setq session (plist-put session (car plist) (cadr plist))
            plist (cddr plist)))
    session))

(defun agent-shell-overview-sessions-session (buffer)
  "Return the session plist of agent shell BUFFER, or nil if it has no id.
It holds :directory, the directory of the shell, :session-id, see
`agent-shell-overview-sessions-session-id', :title, the title the
overview shows, see `agent-shell-overview-title', :started, see
`agent-shell-overview-sessions-started', :activity, the time of its last
activity in integer seconds, :agent, the identifier of its agent config,
:muted and :topic, see `agent-shell-overview-muted' and
`agent-shell-overview-topic'.  Then come the keys of
`agent-shell-overview-sessions-save-functions', then those of the
session the shell resumed that are not there yet, see
`agent-shell-overview-sessions-resumed', except :shelved."
  (when-let* ((id (agent-shell-overview-sessions-session-id buffer)))
    (let* ((agent (ignore-errors (map-elt (agent-shell-get-config buffer) :identifier)))
           (session (append
                     (list :directory (buffer-local-value 'default-directory buffer)
                           :session-id id
                           :title (agent-shell-overview-title buffer)
                           :started (buffer-local-value
                                     'agent-shell-overview-sessions-started buffer)
                           :activity (agent-shell-overview-sessions--activity buffer))
                     (and agent (symbolp agent) (not (eq agent t))
                          (list :agent agent))
                     (list :muted (and (agent-shell-overview-muted-p buffer) t)
                           :topic (buffer-local-value 'agent-shell-overview-topic buffer)
                           :shelved nil))))
      (with-current-buffer buffer
        (run-hook-wrapped
         'agent-shell-overview-sessions-save-functions
         (lambda (function)
           (with-demoted-errors "agent-shell-overview-sessions-save-functions: %S"
             (let ((plist (funcall function buffer)))
               (when (plistp plist)
                 (setq session (agent-shell-overview-sessions--merge session plist)))))
           nil)))
      (let ((resumed (buffer-local-value 'agent-shell-overview-sessions-resumed buffer)))
        (while resumed
          (unless (plist-member session (car resumed))
            (setq session (append session (list (car resumed) (cadr resumed)))))
          (setq resumed (cddr resumed))))
      session)))

(defun agent-shell-overview-sessions--by-started (items started)
  "Return ITEMS sorted by start time, oldest first, as a new list.
STARTED returns the start time of an item in integer seconds, or nil
when unknown, which sorts last.  The sort is stable: items started at
the same time keep their order."
  (seq-sort-by (lambda (item) (or (funcall started item) most-positive-fixnum))
               #'< items))

(defun agent-shell-overview-sessions--live-shells ()
  "Return the live agent shells, but the one being killed."
  (remq agent-shell-overview-sessions--leaving
        (match-buffers '(derived-mode . agent-shell-mode))))

(defun agent-shell-overview-sessions--live-sessions ()
  "Return the session plist of each live agent shell having a session id.
See `agent-shell-overview-sessions-session'.  They come oldest started
first."
  (agent-shell-overview-sessions--by-started
   (delq nil (mapcar #'agent-shell-overview-sessions-session
                     (agent-shell-overview-sessions--live-shells)))
   (lambda (session) (plist-get session :started))))

(defun agent-shell-overview-sessions-label (session)
  "Return the label naming SESSION, a session plist.
It is the :title of SESSION when that is a non-blank string, else the
base name of its directory followed by the first 8 characters of its
session id."
  (let ((title (plist-get session :title)))
    (if (and (stringp title) (not (string-blank-p title)))
        title
      (format "%s %s"
              (file-name-nondirectory
               (directory-file-name (plist-get session :directory)))
              (let ((id (plist-get session :session-id)))
                (substring id 0 (min 8 (length id))))))))

;;;; Start time

(defun agent-shell-overview-sessions--shell-start-time (buffer)
  "Return the start time of agent shell BUFFER, or nil.
See `agent-shell-overview-sessions-started'.  It is the
`agent-shell-overview-start-time-function' of the sessions mode."
  (buffer-local-value 'agent-shell-overview-sessions-started buffer))

(defun agent-shell-overview-sessions--redraw ()
  "Redraw the overview, which orders the shells by start time."
  (with-demoted-errors "Redrawing the agent shell overview: %S"
    (agent-shell-overview-refresh)))

(defun agent-shell-overview-sessions-set-started (buffer started)
  "Give agent shell BUFFER the start time STARTED and reorder the overview.
STARTED is in integer seconds; when nil, BUFFER keeps its own.  See
`agent-shell-overview-sessions-started'."
  (when (and started (buffer-live-p buffer))
    (with-current-buffer buffer
      (setq agent-shell-overview-sessions-started started))
    (agent-shell-overview-sessions--redraw)))

(defun agent-shell-overview-sessions--stamp-live-shells ()
  "Give each live agent shell lacking a start time the current time.
All get the same time, so that they keep their order in the overview."
  (let ((now (time-convert nil 'integer)))
    (dolist (buffer (match-buffers '(derived-mode . agent-shell-mode)))
      (with-current-buffer buffer
        (unless agent-shell-overview-sessions-started
          (setq agent-shell-overview-sessions-started now))))))

;;;; Sessions files

(defun agent-shell-overview-sessions--start-time (pid)
  "Return the start time of process PID in integer seconds, or nil."
  (when-let* ((start (alist-get 'start (process-attributes pid))))
    (time-convert start 'integer)))

(defun agent-shell-overview-sessions--own-file ()
  "Return the sessions file of this Emacs, PID-START.eld.
See `agent-shell-overview-sessions-directory'."
  (expand-file-name
   (or agent-shell-overview-sessions--own-name
       (setq agent-shell-overview-sessions--own-name
             (format "%d-%d.eld" (emacs-pid)
                     (or (agent-shell-overview-sessions--start-time (emacs-pid)) 0))))
   agent-shell-overview-sessions-directory))

(defun agent-shell-overview-sessions--valid-p (session)
  "Return non-nil if SESSION is a well-formed session plist.
A session is a plist with a string :directory and :session-id, a :title
and a :topic nil or a string, a :muted nil or t, a :started and an
:activity nil or an integer, times in seconds, an :agent nil or a symbol
other than t, the identifier of its agent config, and a :shelved nil
for an open session, else the time it was shelved, valid for
`time-convert', or t when that time is unknown.  Other keys are not
looked at."
  (and (plistp session)
       (stringp (plist-get session :directory))
       (stringp (plist-get session :session-id))
       (memq (plist-get session :muted) '(nil t))
       (seq-every-p (lambda (key)
                      (let ((time (plist-get session key)))
                        (or (null time) (integerp time))))
                    '(:started :activity))
       (let ((shelved (plist-get session :shelved)))
         (or (memq shelved '(nil t))
             (ignore-errors (time-convert shelved 'integer))))
       (let ((agent (plist-get session :agent)))
         (and (symbolp agent) (not (eq agent t))))
       (seq-every-p (lambda (key)
                      (let ((value (plist-get session key)))
                        (or (null value) (stringp value))))
                    '(:title :topic))))

(defun agent-shell-overview-sessions--read-file (file)
  "Return the valid session plists saved in sessions FILE, in file order.
FILE holds a list of session plists, see
`agent-shell-overview-sessions--valid-p'; invalid ones are left out.  A
missing, blank or unreadable file holds none."
  (ignore-errors
    (when (file-exists-p file)
      (let ((sessions (with-temp-buffer
                        (insert-file-contents file)
                        (unless (string-blank-p (buffer-string))
                          (read (current-buffer))))))
        (and (proper-list-p sessions)
             (seq-filter #'agent-shell-overview-sessions--valid-p sessions))))))

(defun agent-shell-overview-sessions--text (sessions)
  "Return the text of the list of session plists SESSIONS, for `read'.
Each session goes on its own lines, one key and value per line.  A key
whose value is nil is left out: `plist-get' gives nil for it all the
same."
  (let ((print-length nil)
        (print-level nil))
    (concat "("
            (mapconcat (lambda (session)
                         (concat "("
                                 (mapconcat (lambda (pair)
                                              (format "%S %S" (car pair) (cadr pair)))
                                            (seq-filter #'cadr (seq-partition session 2))
                                            "\n  ")
                                 ")"))
                       sessions "\n ")
            ")\n")))

(defun agent-shell-overview-sessions--write-file (file sessions)
  "Save SESSIONS to FILE, or delete FILE when SESSIONS is empty."
  (if (null sessions)
      (when (file-exists-p file)
        (delete-file file))
    (make-directory (file-name-directory file) t)
    (with-temp-buffer
      (insert (agent-shell-overview-sessions--text sessions))
      (write-region nil nil file nil 'silent))))

(defun agent-shell-overview-sessions-save ()
  "Save the agent shell sessions of this Emacs to its own file.
The file, in `agent-shell-overview-sessions-directory', holds its open
sessions, see `agent-shell-overview-sessions-session', followed by those
it shelved, see `agent-shell-overview-sessions-shelve'.  It is deleted
when it would hold no session.  `agent-shell-overview-sessions-mode'
saves them whenever they change, and when Emacs exits."
  (interactive)
  (agent-shell-overview-sessions--write-file
   (agent-shell-overview-sessions--own-file)
   (append (agent-shell-overview-sessions--live-sessions)
           agent-shell-overview-sessions--shelved)))

(defun agent-shell-overview-sessions--save-safely (&rest _)
  "Save the agent shell sessions, reporting rather than signalling an error.
Any argument is ignored, so that it serves as a hook function."
  (with-demoted-errors "Saving agent shell sessions: %S"
    (agent-shell-overview-sessions-save)))

(defun agent-shell-overview-sessions--exited-p (file)
  "Return non-nil if sessions FILE belongs to an Emacs no longer running.
FILE is named PID-START.eld; the Emacs runs while a process PID exists
that started at START.  Other names never match a running Emacs."
  (let ((name (file-name-nondirectory file)))
    (not (or (equal (expand-file-name file) (agent-shell-overview-sessions--own-file))
             (and (string-match "\\`\\([0-9]+\\)-\\([0-9]+\\)\\.eld\\'" name)
                  (eql (agent-shell-overview-sessions--start-time
                        (string-to-number (match-string 1 name)))
                       (string-to-number (match-string 2 name))))))))

(defun agent-shell-overview-sessions--files (exited)
  "Return the sessions files of other Emacs, those exited if EXITED is non-nil.
Otherwise return those of the other Emacs still running."
  (when (file-directory-p agent-shell-overview-sessions-directory)
    (seq-filter (lambda (file)
                  (and (not (equal (expand-file-name file)
                                   (agent-shell-overview-sessions--own-file)))
                       (eq (and (agent-shell-overview-sessions--exited-p file) t)
                           (and exited t))))
                (directory-files agent-shell-overview-sessions-directory t
                                 "\\.eld\\'"))))

(defun agent-shell-overview-sessions--open-ids ()
  "Return the session ids of the agent shells open in this Emacs."
  (delq nil (mapcar #'agent-shell-overview-sessions-session-id
                    (agent-shell-overview-sessions--live-shells))))

(defun agent-shell-overview-sessions--offered (file)
  "Return the sessions saved in FILE that are not open in this Emacs."
  (let ((open (agent-shell-overview-sessions--open-ids)))
    (seq-remove (lambda (session)
                  (member (plist-get session :session-id) open))
                (agent-shell-overview-sessions--read-file file))))

(defun agent-shell-overview-sessions--drop (file ids)
  "Remove the sessions whose id is in IDS from sessions FILE.
FILE is deleted once empty.  Otherwise it keeps its modification time,
which tells when its Emacs exited."
  (let ((mtime (file-attribute-modification-time (file-attributes file))))
    (agent-shell-overview-sessions--write-file
     file
     (seq-remove (lambda (session)
                   (member (plist-get session :session-id) ids))
                 (agent-shell-overview-sessions--read-file file)))
    (when (and mtime (file-exists-p file))
      (set-file-times file mtime))))

;;;; Resuming

(defun agent-shell-overview-sessions--find-config (identifier)
  "Return the agent config whose identifier is IDENTIFIER, or nil if none.
The configs are those of `agent-shell-agent-configs', whose entries are
configs or functions returning one; the functions are called in order
only until one returns the config of IDENTIFIER."
  (seq-some (lambda (entry)
              (let ((config (if (functionp entry) (funcall entry) entry)))
                (and (eq (map-elt config :identifier) identifier) config)))
            (if (functionp agent-shell-agent-configs)
                (funcall agent-shell-agent-configs)
              agent-shell-agent-configs)))

(defun agent-shell-overview-sessions-default-config (session)
  "Return the agent config resuming SESSION, a session plist, or nil.
It is the config of `agent-shell-agent-configs' whose identifier is the
:agent of SESSION.  A session without :agent is resumed with the agent
of `agent-shell-preferred-agent-config' when that names one, else with
the one `agent-shell-select-config' asks for."
  (if-let* ((agent (plist-get session :agent)))
      (agent-shell-overview-sessions--find-config agent)
    (let ((preferred agent-shell-preferred-agent-config))
      (or (pcase preferred
            ((and (pred symbolp) (pred identity))
             (agent-shell-overview-sessions--find-config preferred))
            (`(auto . ,(and agent (pred symbolp)))
             (agent-shell-overview-sessions--find-config agent))
            ((pred consp)
             (and (map-elt preferred :identifier) preferred)))
          (agent-shell-select-config
           :prompt (format "Resume %s with agent: "
                           (agent-shell-overview-sessions-label session)))))))

(defun agent-shell-overview-sessions--apply (session)
  "Give this agent shell what saved SESSION holds, then run the resume hooks.
The shell gets the title, start time, last activity, mute state and
topic of SESSION, and keeps SESSION as the session it resumed, see
`agent-shell-overview-sessions-resumed'.  Then
`agent-shell-overview-sessions-resume-functions' run."
  (let ((buffer (current-buffer)))
    (setq agent-shell-overview-sessions-resumed session)
    (when-let* ((title (plist-get session :title))
                ((fboundp 'agent-shell--set-session-title)))
      ;; Not every agent reports the title of a resumed session.
      ;; `agent-shell--set-session-title' is internal to agent-shell.
      (with-demoted-errors "Setting the session title: %S"
        (agent-shell--set-session-title title)))
    (setq agent-shell-overview-sessions-started
          (or (plist-get session :started) (time-convert nil 'integer)))
    (when-let* ((activity (plist-get session :activity)))
      (setq-local agent-shell-overview-restored-time (time-convert activity 'list)))
    (setq agent-shell-overview-muted (and (plist-get session :muted) t))
    (setq agent-shell-overview-topic (plist-get session :topic))
    (run-hook-wrapped
     'agent-shell-overview-sessions-resume-functions
     (lambda (function)
       (with-demoted-errors "agent-shell-overview-sessions-resume-functions: %S"
         (when (buffer-live-p buffer)
           (with-current-buffer buffer
             (funcall function session))))
       nil))))

(defun agent-shell-overview-sessions-start (session)
  "Resume saved SESSION in its directory and return the shell buffer.
SESSION is a session plist.  Its agent config is that of
`agent-shell-overview-sessions-config-function'; when there is none, a
user error tells so before any shell starts.  The shell gets back what
SESSION holds, see `agent-shell-overview-sessions-resume-functions'."
  (let* ((default-directory (file-name-as-directory (plist-get session :directory)))
         (config (or (funcall agent-shell-overview-sessions-config-function session)
                     (user-error "No agent config `%s' to resume session %s"
                                 (plist-get session :agent)
                                 (agent-shell-overview-sessions-label session))))
         (buffer (let ((agent-shell-overview-sessions--resuming session))
                   (agent-shell-start :config config
                                      :session-id (plist-get session :session-id)))))
    (agent-shell-overview-sessions--redraw)
    buffer))

;;;; Following the shells

(defun agent-shell-overview-sessions--on-clean-up (buffer)
  "Keep the session of agent shell BUFFER, being killed, and save the others.
The session is kept for a new shell resuming it, see
`agent-shell-overview-sessions--closed'; the saved sessions no longer
hold it."
  (with-demoted-errors "Keeping the session of a killed agent shell: %S"
    (when-let* ((session (agent-shell-overview-sessions-session buffer)))
      (puthash (plist-get session :session-id) session
               agent-shell-overview-sessions--closed)))
  (let ((agent-shell-overview-sessions--leaving buffer))
    (agent-shell-overview-sessions--save-safely)))

(defconst agent-shell-overview-sessions--save-events
  '(init-finished session-title-changed session-restored input-submitted
                  turn-complete config-option-update)
  "The events of `agent-shell' after which the sessions are saved.")

(defun agent-shell-overview-sessions--subscribe ()
  "Save the sessions on the events of this agent shell, unless done already.
See `agent-shell-overview-sessions--save-events'.  On the `clean-up'
event, see `agent-shell-overview-sessions--on-clean-up'."
  (unless agent-shell-overview-sessions--subscriptions
    (let ((buffer (current-buffer)))
      (dolist (event agent-shell-overview-sessions--save-events)
        (push (agent-shell-subscribe-to
               :shell-buffer buffer :event event
               :on-event #'agent-shell-overview-sessions--save-safely)
              agent-shell-overview-sessions--subscriptions))
      (push (agent-shell-subscribe-to
             :shell-buffer buffer :event 'clean-up
             :on-event (lambda (_event)
                         (agent-shell-overview-sessions--on-clean-up buffer)))
            agent-shell-overview-sessions--subscriptions))))

(defun agent-shell-overview-sessions--unsubscribe ()
  "Stop saving the sessions on the events of this agent shell."
  (dolist (subscription agent-shell-overview-sessions--subscriptions)
    (ignore-errors (agent-shell-unsubscribe :subscription subscription)))
  (setq agent-shell-overview-sessions--subscriptions nil))

(defun agent-shell-overview-sessions--setup ()
  "Follow this new agent shell, and give it back the session it resumes.
The session is the one `agent-shell-overview-sessions-start' resumes, or
else the one a shell killed in this Emacs had, when this shell resumes
its id, see `agent-shell-overview-sessions--apply'.  Without one, the
shell starts now.  The sessions are saved."
  (let* ((id (agent-shell-overview-sessions-session-id (current-buffer)))
         (session (or agent-shell-overview-sessions--resuming
                      (and id (gethash id agent-shell-overview-sessions--closed)))))
    (setq agent-shell-overview-sessions--resuming nil)
    (when id
      (remhash id agent-shell-overview-sessions--closed))
    (agent-shell-overview-sessions--subscribe)
    (if session
        (agent-shell-overview-sessions--apply session)
      (unless agent-shell-overview-sessions-started
        (setq agent-shell-overview-sessions-started (time-convert nil 'integer))))
    (agent-shell-overview-sessions--redraw)
    (agent-shell-overview-sessions--save-safely)))

;;;; Shelving

(defun agent-shell-overview-sessions--shelved-session (id)
  "Return the session of id ID this Emacs shelved, or nil when none."
  (seq-find (lambda (shelved)
              (equal (plist-get shelved :session-id) id))
            agent-shell-overview-sessions--shelved))

(defun agent-shell-overview-sessions--shelved-add (session)
  "Add shelved SESSION to the sessions this Emacs shelved.
It takes the place of one with the same id, and the sessions stay sorted
by the time they were shelved, oldest first, those shelved at the same
time in the order they were added."
  (let ((id (plist-get session :session-id)))
    (setq agent-shell-overview-sessions--shelved
          (seq-sort-by (lambda (shelved) (plist-get shelved :shelved))
                       #'<
                       (append (seq-remove (lambda (shelved)
                                             (equal (plist-get shelved :session-id) id))
                                           agent-shell-overview-sessions--shelved)
                               (list session))))))

(defun agent-shell-overview-sessions--shelved-remove (id)
  "Remove the session of id ID from the sessions this Emacs shelved.
Return the session removed, or nil when none was shelved with ID."
  (when-let* ((removed (agent-shell-overview-sessions--shelved-session id)))
    (setq agent-shell-overview-sessions--shelved
          (delq removed agent-shell-overview-sessions--shelved))
    removed))

(defun agent-shell-overview-sessions--shelved-plist (session time)
  "Return SESSION as a shelved session, keeping all its keys.
Its :muted becomes t or nil, and its :shelved integer seconds; when its
:shelved is nil or t, the time it was shelved is unknown, and TIME, in
integer seconds, is used instead.  SESSION is not modified."
  (let ((shelved (plist-get session :shelved)))
    (agent-shell-overview-sessions--merge
     session
     (list :muted (and (plist-get session :muted) t)
           :shelved (if (memq shelved '(nil t))
                        time
                      (time-convert shelved 'integer))))))

(defun agent-shell-overview-sessions--shelve-shell (shell)
  "Shelve agent SHELL after confirmation.
See `agent-shell-overview-sessions-shelve'."
  (let* ((session (or (agent-shell-overview-sessions-session shell)
                      (user-error "%s has no session to shelve" (buffer-name shell))))
         (id (plist-get session :session-id))
         (title (plist-get session :title))
         ;; `agent-shell--pending-directory-cleanup' is internal to
         ;; agent-shell: a temporary shell deletes its directory when
         ;; killed, which would leave nothing to resume in.
         (cleanup (and (boundp 'agent-shell--pending-directory-cleanup)
                       (buffer-local-value 'agent-shell--pending-directory-cleanup
                                           shell))))
    (when (y-or-n-p (format "Shelve %s%s? " title
                            (if (memq (ignore-errors (agent-shell-status :shell-buffer shell))
                                      '(busy blocked))
                                ", interrupting its current turn"
                              "")))
      (agent-shell-overview-sessions--shelved-add
       (agent-shell-overview-sessions--merge
        session (list :shelved (time-convert nil 'integer))))
      (unwind-protect
          (progn
            (when cleanup
              (with-current-buffer shell
                (setq-local agent-shell--pending-directory-cleanup nil)))
            (kill-buffer shell))
        (when (buffer-live-p shell)
          (when cleanup
            (with-current-buffer shell
              (setq-local agent-shell--pending-directory-cleanup cleanup)))
          (agent-shell-overview-sessions--shelved-remove id)))
      (with-demoted-errors "Redrawing the agent shell overview: %S"
        (agent-shell-overview-refresh))
      (agent-shell-overview-sessions--save-safely))))

(defun agent-shell-overview-sessions-shelve (&optional shell)
  "Shelve agent SHELL, after confirmation: kill it, to resume it later.
Its session joins the sessions this Emacs shelved, which the overview
lists in its Parked group, and the shell is killed, which shuts its
agent down.  A shell in a turn has it interrupted, which the
confirmation tells; `agent-shell' may still ask about its queued
prompts.
The directory a temporary shell would delete on its kill is kept for
the resume.  When the shell outlives the kill, declined, failed or quit,
its session leaves the shelved ones again.  The sessions are saved.

Interactively, SHELL is the shell of the row at point in the overview,
and elsewhere the current buffer."
  (interactive)
  (let ((shell (or shell
                   (if (derived-mode-p 'agent-shell-overview-mode)
                       (let ((id (agent-shell-overview-row-at-point)))
                         (cond ((buffer-live-p id) id)
                               ((consp id)
                                (let ((help (plist-get id :help)))
                                  (user-error "%s" (or (if (functionp help)
                                                           (funcall help id)
                                                         help)
                                                       "No agent shell on this row"))))
                               (t (user-error "No agent shell on this line"))))
                     (current-buffer)))))
    (unless (agent-shell-overview-sessions--shell-p shell)
      (user-error "Not an agent shell"))
    (agent-shell-overview-sessions--shelve-shell shell)))

(defun agent-shell-overview-sessions--unshelve (session)
  "Resume shelved SESSION in a new shell and return its buffer.
SESSION leaves the sessions this Emacs shelved, and goes back to them
unless a live shell comes out of the start, whether the start fails or
is quit.  A user error tells when its directory is gone, or when it is
no longer shelved.  The sessions are saved."
  (let ((directory (plist-get session :directory))
        (id (plist-get session :session-id)))
    (unless (file-directory-p directory)
      (user-error "Directory %s no longer exists" (abbreviate-file-name directory)))
    (let ((shelved (or (agent-shell-overview-sessions--shelved-remove id)
                       (user-error "Session %s is no longer shelved" id)))
          buffer)
      (unwind-protect
          (setq buffer (agent-shell-overview-sessions-start shelved))
        (unless (buffer-live-p buffer)
          (agent-shell-overview-sessions--shelved-add shelved)))
      (agent-shell-overview-sessions--save-safely)
      buffer)))

;;;; Transcripts

(defun agent-shell-overview-sessions-transcript-directory (directory)
  "Return the directory of the transcripts of the sessions in DIRECTORY, or nil.
It is nil when `agent-shell-transcript-file-path-function' is nil, as
no transcript is written then.  Otherwise it is the \"transcripts\"
directory of the data of `agent-shell', as
`agent-shell-dot-subdir-function' gives it: by default the
.agent-shell/transcripts directory of DIRECTORY.  Another function is
called in DIRECTORY, outside of any shell, which may give the directory
of another project.  A `agent-shell-transcript-file-path-function' of
your own may put the transcripts elsewhere: give then
`agent-shell-overview-sessions-transcript-directory-function' a function
of your own as well."
  (when agent-shell-transcript-file-path-function
    (let ((directory (file-name-as-directory directory)))
      ;; `agent-shell--dot-subdir-in-repo' is internal to agent-shell; it
      ;; is only compared with, as it reads the directory of the shell.
      (if (memq agent-shell-dot-subdir-function '(nil agent-shell--dot-subdir-in-repo))
          (expand-file-name ".agent-shell/transcripts" directory)
        (with-temp-buffer
          (setq default-directory directory)
          (ignore-errors (funcall agent-shell-dot-subdir-function "transcripts")))))))

(defun agent-shell-overview-sessions--transcript-id (file)
  "Return the session id in the front matter of transcript FILE, or nil.
Only the start of FILE is read."
  (ignore-errors
    (with-temp-buffer
      (insert-file-contents file nil 0 4096)
      (goto-char (point-min))
      (when (and (looking-at-p "---\n")
                 (re-search-forward "^session_id: \"\\([^\"\n]*\\)\"$"
                                    (save-excursion
                                      (forward-line 1)
                                      (or (re-search-forward "^---$" nil t)
                                          (point-max)))
                                    t))
        (match-string 1)))))

(defun agent-shell-overview-sessions-latest-transcript (session)
  "Return the latest transcript file of SESSION, a session plist, or nil.
Transcripts are the .md files `agent-shell' writes in the directory that
`agent-shell-overview-sessions-transcript-directory-function' gives for
the directory of SESSION, each starting with a front matter holding the
id of its session.  The latest is the most recently modified one holding
the id of SESSION.  Only that directory is listed, and only the start
of its files is read, newest first, until one matches."
  (when-let* ((directory (ignore-errors
                           (funcall agent-shell-overview-sessions-transcript-directory-function
                                    (plist-get session :directory))))
              ((file-directory-p directory))
              (id (plist-get session :session-id)))
    (seq-find (lambda (file)
                (equal (agent-shell-overview-sessions--transcript-id file) id))
              (mapcar #'car
                      (sort (directory-files-and-attributes directory t "\\.md\\'" t)
                            (lambda (a b)
                              (time-less-p (file-attribute-modification-time (cdr b))
                                           (file-attribute-modification-time (cdr a)))))))))

(defconst agent-shell-overview-sessions--transcript-buffer "*Agent Shell Transcript*"
  "Name of the buffer showing the transcript of a shelved session.")

(defun agent-shell-overview-sessions--show-transcript (file title)
  "Show transcript FILE of the session TITLE read-only, at its end.
It shows in an ordinary window, the selected window staying selected,
see `agent-shell-overview-display-buffer'."
  (let ((buffer (get-buffer-create agent-shell-overview-sessions--transcript-buffer)))
    (with-current-buffer buffer
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert-file-contents file)
        (when (and (fboundp 'markdown-mode) (not (derived-mode-p 'markdown-mode)))
          (markdown-mode))
        (setq buffer-read-only t)
        (setq default-directory (file-name-directory file))
        (setq header-line-format
              (format " %s · %s" title (abbreviate-file-name file)))
        (goto-char (point-max))))
    (let ((window (agent-shell-overview-display-buffer buffer)))
      (when (window-live-p window)
        (with-selected-window window
          (goto-char (point-max))
          (recenter -1))))))

;;;; Overview entries

(defun agent-shell-overview-sessions--no-transcript (session title)
  "Describe shelved SESSION of title TITLE, which has no transcript."
  (format "Shelved %s, in %s, since %s; no transcript"
          title
          (abbreviate-file-name (plist-get session :directory))
          (format-time-string "%F %R" (plist-get session :shelved))))

(defun agent-shell-overview-sessions--shelved-help (_entry)
  "Return the help of the overview row of a shelved session."
  (substitute-command-keys
   (concat "\\<agent-shell-overview-mode-map>Shelved session: "
           "\\[agent-shell-overview-goto-keep] resumes it, "
           "\\[agent-shell-overview-kill] forgets it")))

(defun agent-shell-overview-sessions--shelved-update (id key value)
  "Give the session of id ID this Emacs shelved VALUE as its KEY.
Return non-nil if such a session is shelved."
  (when-let* ((session (agent-shell-overview-sessions--shelved-session id)))
    (setq agent-shell-overview-sessions--shelved
          (mapcar (lambda (shelved)
                    (if (eq shelved session)
                        (agent-shell-overview-sessions--merge shelved (list key value))
                      shelved))
                  agent-shell-overview-sessions--shelved))
    t))

(defun agent-shell-overview-sessions--entry (session)
  "Return the overview entry of shelved SESSION.
See `agent-shell-overview-entry-functions'.  It is in the Parked group,
in state `shelved', its time that of its shelving.  Going to it shows
its preview, then resumes it after confirmation, the preview staying
shown if declined; killing it forgets it after confirmation.  Its
preview is its latest transcript, see
`agent-shell-overview-sessions-latest-transcript'.  Its topic can be
set.  Its id is (shelved . ID), ID its session id, so that it is
`equal' to no other row."
  (let ((id (plist-get session :session-id))
        (title (agent-shell-overview-sessions-label session)))
    (list :id (cons 'shelved id)
          :title title
          :state 'shelved
          :time (plist-get session :shelved)
          :directory (plist-get session :directory)
          :topic (plist-get session :topic)
          :group 'parked
          :goto
          (lambda (_entry)
            ;; The transcript is shown before the question and stays
            ;; shown if it is declined; without one, the question tells
            ;; what the preview would.  A quit, unlike a plain return,
            ;; has the overview select again the window it left.
            (let ((file (agent-shell-overview-sessions-latest-transcript session)))
              (when file
                (agent-shell-overview-sessions--show-transcript file title))
              (unless (y-or-n-p
                       (if file
                           (format "Resume shelved session %s? " title)
                         (format "%s; resume it? "
                                 (agent-shell-overview-sessions--no-transcript
                                  session title))))
                (signal 'quit nil)))
            (agent-shell-overview-sessions--unshelve session))
          :preview
          (lambda (_entry)
            (if-let* ((file (agent-shell-overview-sessions-latest-transcript session)))
                (agent-shell-overview-sessions--show-transcript file title)
              (message "%s; %s resumes it"
                       (agent-shell-overview-sessions--no-transcript session title)
                       (substitute-command-keys
                        (concat "\\<agent-shell-overview-mode-map>"
                                "\\[agent-shell-overview-goto-keep]")))))
          :kill
          (lambda (_entry)
            (when (y-or-n-p (format "Forget shelved session %s? " title))
              (agent-shell-overview-sessions--shelved-remove id)
              (agent-shell-overview-sessions--save-safely)))
          :set-topic
          (lambda (_entry topic)
            (when (agent-shell-overview-sessions--shelved-update id :topic topic)
              (agent-shell-overview-sessions--save-safely)))
          :help #'agent-shell-overview-sessions--shelved-help)))

(defun agent-shell-overview-sessions--entries ()
  "Return an overview entry for each shelved session, oldest shelved first.
See `agent-shell-overview-sessions--entry'."
  (mapcar #'agent-shell-overview-sessions--entry
          agent-shell-overview-sessions--shelved))

;;;; Listing and resuming any session

(defun agent-shell-overview-sessions-list ()
  "Return the agent shell sessions this Emacs can switch to or resume.
Each is a session plist, see `agent-shell-overview-sessions-session',
with a :state STATE: `live' for an open shell, whose plist also holds
:buffer BUFFER, `shelved' for a session this Emacs shelved, and `saved'
for one the sessions file of an exited Emacs holds, see
`agent-shell-overview-sessions-restore'; such a file holds shelved
sessions too, which are `shelved'.  Each session comes once, live first,
then shelved here, then saved.  No process runs; the sessions files are
read."
  (let ((seen (make-hash-table :test #'equal))
        sessions)
    (cl-flet ((add (session state &rest more)
                (let ((id (plist-get session :session-id)))
                  (unless (gethash id seen)
                    (puthash id t seen)
                    (push (agent-shell-overview-sessions--merge
                           session (append (list :state state) more))
                          sessions)))))
      (dolist (buffer (agent-shell-overview-sessions--live-shells))
        (when-let* ((session (agent-shell-overview-sessions-session buffer)))
          (add session 'live :buffer buffer)))
      (dolist (session agent-shell-overview-sessions--shelved)
        (add session 'shelved))
      (dolist (file (agent-shell-overview-sessions--files t))
        (dolist (session (agent-shell-overview-sessions--read-file file))
          (add session (if (plist-get session :shelved) 'shelved 'saved)))))
    (nreverse sessions)))

(defun agent-shell-overview-sessions--saved-session (id)
  "Return (FILE . SESSION) for the session of id ID an exited Emacs saved.
Return nil when no sessions file of an exited Emacs holds it."
  (seq-some (lambda (file)
              (when-let* ((session (seq-find
                                    (lambda (session)
                                      (equal (plist-get session :session-id) id))
                                    (agent-shell-overview-sessions--read-file file))))
                (cons file session)))
            (agent-shell-overview-sessions--files t)))

(defun agent-shell-overview-sessions-resume (session-id directory &optional title)
  "Show the agent shell of SESSION-ID, resuming its session when not open.
A session this Emacs shelved is unshelved; one the sessions file of an
exited Emacs holds is resumed as saved there, and leaves that file; any
other is resumed in DIRECTORY, with TITLE when non-nil, with the agent
config `agent-shell-overview-sessions-config-function' gives for a
session without :agent.  A session saved by another Emacs still running,
where it may be open, signals a user error, as does a directory that no
longer exists.  The sessions are saved.  Return the shell buffer."
  (if-let* ((open (seq-find (lambda (buffer)
                              (equal (agent-shell-overview-sessions-session-id buffer)
                                     session-id))
                            (agent-shell-overview-sessions--live-shells))))
      (progn (pop-to-buffer open) open)
    (let ((buffer
           (if-let* ((shelved (agent-shell-overview-sessions--shelved-session
                               session-id)))
               (agent-shell-overview-sessions--unshelve shelved)
             (if-let* ((saved (agent-shell-overview-sessions--saved-session session-id)))
                 (let ((saved-directory (plist-get (cdr saved) :directory)))
                   (unless (file-directory-p saved-directory)
                     (user-error "Directory %s no longer exists"
                                 (abbreviate-file-name saved-directory)))
                   (prog1 (agent-shell-overview-sessions-start (cdr saved))
                     (agent-shell-overview-sessions--drop (car saved) (list session-id))))
               (when (seq-some (lambda (file)
                                 (seq-some (lambda (session)
                                             (equal (plist-get session :session-id)
                                                    session-id))
                                           (agent-shell-overview-sessions--read-file file)))
                               (agent-shell-overview-sessions--files nil))
                 (user-error "Session %s belongs to another running Emacs" session-id))
               (unless (file-directory-p directory)
                 (user-error "Directory %s no longer exists"
                             (abbreviate-file-name directory)))
               (agent-shell-overview-sessions-start
                (list :directory directory :session-id session-id :title title))))))
      (agent-shell-overview-sessions--save-safely)
      (with-demoted-errors "Redrawing the agent shell overview: %S"
        (agent-shell-overview-refresh))
      buffer)))

;;;; Restoring the sessions of an exited Emacs

(defconst agent-shell-overview-sessions--restore-buffer "*Agent Shell Restore*"
  "Name of the buffer listing the sessions to restore.")

(defvar-local agent-shell-overview-sessions--restore-file nil
  "Sessions file of the exited Emacs listed in this restore buffer.")

(defvar-local agent-shell-overview-sessions--restore-sessions nil
  "Session plists listed in this restore buffer, in the order of their file.
The :shelved of a shelved session is the time it was shelved in integer
seconds.")

(defvar-local agent-shell-overview-sessions--restore-actions nil
  "Hash table from the session id of each listed session to its action.
An action is `restore', `park', `shelve', `drop' or `later', see
`agent-shell-overview-sessions-restore-mode'.")

(defconst agent-shell-overview-sessions--restore-action-faces
  '((restore . agent-shell-overview-finished)
    (park . agent-shell-overview-dim)
    (shelve . agent-shell-overview-dim)
    (drop . agent-shell-overview-blocked)
    (later . agent-shell-overview-dim))
  "Face of each action in the list of the sessions to restore.")

(defun agent-shell-overview-sessions--exited-files ()
  "Return the sessions files of exited Emacs having a session to offer.
Each element is (FILE . SESSIONS), newest file first."
  (let (files)
    (dolist (file (agent-shell-overview-sessions--files t))
      (when-let* ((sessions (agent-shell-overview-sessions--offered file)))
        (push (cons file sessions) files)))
    (sort files
          (lambda (a b)
            (time-less-p (file-attribute-modification-time (file-attributes (car b)))
                         (file-attribute-modification-time (file-attributes (car a))))))))

(defun agent-shell-overview-sessions--exited-label (file sessions)
  "Return the line describing the SESSIONS of FILE in the Emacs prompt."
  (format "%s · %d shell%s: %s"
          (format-time-string "%Y-%m-%d %H:%M"
                              (file-attribute-modification-time (file-attributes file)))
          (length sessions) (if (cdr sessions) "s" "")
          (truncate-string-to-width
           (mapconcat #'agent-shell-overview-sessions-label sessions ", ")
           60 nil nil "…")))

(defun agent-shell-overview-sessions--choose-exited-file (files)
  "Ask which of FILES to restore sessions from and return it.
FILES is as returned by `agent-shell-overview-sessions--exited-files'."
  (let (candidates)
    (dolist (entry files)
      (let* ((label (agent-shell-overview-sessions--exited-label (car entry) (cdr entry)))
             (unique label)
             (n 1))
        (while (assoc unique candidates)
          (setq unique (format "%s <%d>" label (setq n (1+ n)))))
        (push (cons unique (car entry)) candidates)))
    (setq candidates (nreverse candidates))
    (cdr (assoc (completing-read
                 "Restore the sessions of: "
                 (lambda (string predicate action)
                   (if (eq action 'metadata)
                       '(metadata (display-sort-function . identity)
                                  (cycle-sort-function . identity))
                     (complete-with-action action candidates string predicate)))
                 nil t)
                candidates))))

(defun agent-shell-overview-sessions--restore-default (session)
  "Return the action listed SESSION starts with.
It is `shelve' for a shelved session, else `later' when its directory
no longer exists, else `park' for a muted session and `restore' for
another."
  (cond ((plist-get session :shelved) 'shelve)
        ((not (file-directory-p (plist-get session :directory))) 'later)
        ((plist-get session :muted) 'park)
        (t 'restore)))

(defun agent-shell-overview-sessions--restore-action (session)
  "Return the action of listed SESSION.
See `agent-shell-overview-sessions--restore-actions'."
  (or (gethash (plist-get session :session-id)
               agent-shell-overview-sessions--restore-actions)
      (agent-shell-overview-sessions--restore-default session)))

(defun agent-shell-overview-sessions--idle (time)
  "Return the time elapsed since TIME, as \"<1m\", \"12m\", \"5h\" or \"3d\".
Each is rounded down.  The result is empty when TIME is nil."
  (if time
      (let ((seconds (max 0 (round (float-time (time-since time))))))
        (cond ((< seconds 60) "<1m")
              ((< seconds 3600) (format "%dm" (/ seconds 60)))
              ((< seconds 86400) (format "%dh" (/ seconds 3600)))
              (t (format "%dd" (/ seconds 86400)))))
    ""))

;; The idle time of a row is computed when the row is built, so the list
;; shows it as of its last drawing.  `revert-buffer' (`g') refreshes it.
(defun agent-shell-overview-sessions--restore-entry (session)
  "Return the entry of listed SESSION, for variable `tabulated-list-groups'.
Its id is SESSION, its first column its action, its second the label of
the session, see `agent-shell-overview-sessions-label', then the
columns of `agent-shell-overview-sessions-restore-columns', then the
time elapsed since its last activity and the time of that activity,
both when known.  The label of a muted or shelved session is dimmed."
  (let ((activity (plist-get session :activity))
        (action (agent-shell-overview-sessions--restore-action session)))
    (list session
          (vconcat
           (list (propertize (symbol-name action) 'face
                             (alist-get action
                                        agent-shell-overview-sessions--restore-action-faces))
                 (propertize (agent-shell-overview-sessions-label session)
                             'face (and (or (plist-get session :muted)
                                            (plist-get session :shelved))
                                        'agent-shell-overview-dim)))
           (mapcar (lambda (column)
                     (let ((text (ignore-errors (funcall (nth 2 column) session))))
                       (if (stringp text) text "")))
                   agent-shell-overview-sessions-restore-columns)
           (list (agent-shell-overview-sessions--idle activity)
                 (if activity
                     (format-time-string "%Y-%m-%d %H:%M" activity)
                   ""))))))

(defun agent-shell-overview-sessions--restore-heading-text (directory)
  "Return the heading of the group of the listed sessions in DIRECTORY.
It is DIRECTORY abbreviated, followed by a dimmed \" (missing)\" when
DIRECTORY no longer exists.  Its text property
`agent-shell-overview-sessions-group' is DIRECTORY."
  (propertize (concat (abbreviate-file-name directory)
                      (unless (file-directory-p directory)
                        (propertize " (missing)" 'face 'agent-shell-overview-dim)))
              'agent-shell-overview-sessions-group directory))

(defun agent-shell-overview-sessions--restore-groups ()
  "Return the variable `tabulated-list-groups' of the listed sessions.
The sessions are grouped by directory, the sessions of a group by last
activity, most recent first, and the groups by that of their most recent
session; sessions and groups with no known activity come last, in the
order of the sessions file."
  (let (groups)
    (dolist (session (seq-sort-by (lambda (session)
                                    (or (plist-get session :activity)
                                        most-negative-fixnum))
                                  #'> agent-shell-overview-sessions--restore-sessions))
      (let ((directory (plist-get session :directory)))
        (if-let* ((group (assoc directory groups)))
            (push session (cdr group))
          (push (list directory session) groups))))
    (mapcar (lambda (group)
              (cons (agent-shell-overview-sessions--restore-heading-text (car group))
                    (mapcar #'agent-shell-overview-sessions--restore-entry
                            (reverse (cdr group)))))
            (nreverse groups))))

(defun agent-shell-overview-sessions--restore-header ()
  "Return the header line of the list of the sessions to restore.
It gives when the Emacs exited, from the time its sessions file was last
written, and the keys of the actions."
  (concat " Sessions of the Emacs that exited "
          (format-time-string "%Y-%m-%d %H:%M"
                              (file-attribute-modification-time
                               (file-attributes agent-shell-overview-sessions--restore-file)))
          " · "
          (substitute-command-keys
           (concat "\\<agent-shell-overview-sessions-restore-mode-map>"
                   "\\[agent-shell-overview-sessions-restore-mark-restore] restore  "
                   "\\[agent-shell-overview-sessions-restore-mark-park] park  "
                   "\\[agent-shell-overview-sessions-restore-mark-shelve] shelve  "
                   "\\[agent-shell-overview-sessions-restore-mark-drop] drop  "
                   "\\[agent-shell-overview-sessions-restore-mark-default] default  "
                   "\\[agent-shell-overview-sessions-restore-later-all] all later  "
                   "\\[agent-shell-overview-sessions-restore-execute] apply  "
                   "\\[agent-shell-overview-sessions-restore-quit] cancel"))))

(defun agent-shell-overview-sessions--restore-populate ()
  "Fill this buffer with the sessions of its file not open in this Emacs.
Each starts with its default action, see
`agent-shell-overview-sessions--restore-default'.  A session shelved at
an unknown time, :shelved t, gets the modification time of the file as
the time it was shelved."
  (let ((mtime (time-convert (file-attribute-modification-time
                              (file-attributes agent-shell-overview-sessions--restore-file))
                             'integer)))
    (setq agent-shell-overview-sessions--restore-sessions
          (mapcar (lambda (session)
                    (if (plist-get session :shelved)
                        (agent-shell-overview-sessions--shelved-plist session mtime)
                      session))
                  (agent-shell-overview-sessions--offered
                   agent-shell-overview-sessions--restore-file))))
  (setq agent-shell-overview-sessions--restore-actions (make-hash-table :test #'equal))
  (dolist (session agent-shell-overview-sessions--restore-sessions)
    (puthash (plist-get session :session-id)
             (agent-shell-overview-sessions--restore-default session)
             agent-shell-overview-sessions--restore-actions))
  (setq tabulated-list-format
        (vconcat
         (list '("Action" 7 nil)
               (list "Name"
                     (apply #'max 4 (mapcar (lambda (session)
                                              (string-width
                                               (agent-shell-overview-sessions-label
                                                session)))
                                            agent-shell-overview-sessions--restore-sessions))
                     nil))
         (mapcar (lambda (column)
                   (append (list (nth 0 column) (nth 1 column) nil)
                           (nthcdr 3 column)))
                 agent-shell-overview-sessions-restore-columns)
         (list '("Idle" 5 nil :right-align t)
               '("Last activity" 16 nil))))
  (setq-local header-line-format (agent-shell-overview-sessions--restore-header))
  (tabulated-list-print))

(defun agent-shell-overview-sessions--restore-revert (&rest _)
  "Read the sessions file again and reset the actions, for `revert-buffer'."
  (agent-shell-overview-sessions--restore-populate))

(defun agent-shell-overview-sessions--restore-heading ()
  "Return the directory of the group heading on this line, or nil."
  (get-text-property (pos-bol) 'agent-shell-overview-sessions-group))

(defun agent-shell-overview-sessions--restore-row ()
  "Return the session on this row, or signal a user error."
  (or (tabulated-list-get-id)
      (user-error "No session on this line")))

(defun agent-shell-overview-sessions--restore-targets ()
  "Return the sessions a mark acts on at point.
On a group heading, they are the sessions of its group, else the session
on this row."
  (if-let* ((directory (agent-shell-overview-sessions--restore-heading)))
      (seq-filter (lambda (session)
                    (equal (plist-get session :directory) directory))
                  agent-shell-overview-sessions--restore-sessions)
    (list (agent-shell-overview-sessions--restore-row))))

(defun agent-shell-overview-sessions--restore-set (action)
  "Give the sessions at point ACTION and move down.
ACTION nil gives each its default action, see
`agent-shell-overview-sessions--restore-default'.  On a group heading,
every session of the group gets it and point moves to the next heading,
else the session on this row does and point moves to the next line."
  (let ((heading (and (agent-shell-overview-sessions--restore-heading)
                      (line-number-at-pos))))
    (dolist (session (agent-shell-overview-sessions--restore-targets))
      (puthash (plist-get session :session-id)
               (or action (agent-shell-overview-sessions--restore-default session))
               agent-shell-overview-sessions--restore-actions))
    (tabulated-list-print t)
    (if (not heading)
        (forward-line 1)
      ;; Printing again keeps the lines in place, but point only on a row.
      (goto-char (point-min))
      (forward-line heading)
      (while (not (or (eobp) (agent-shell-overview-sessions--restore-heading)))
        (forward-line 1)))))

(defun agent-shell-overview-sessions--restore-check-directory ()
  "Signal a user error when the directory of the sessions at point is gone.
They are the session on this row, or those of the group heading on this
line, which share their directory."
  (let ((directory (or (agent-shell-overview-sessions--restore-heading)
                       (plist-get (agent-shell-overview-sessions--restore-row)
                                  :directory))))
    (unless (file-directory-p directory)
      (user-error "Directory %s no longer exists" (abbreviate-file-name directory)))))

(defun agent-shell-overview-sessions-restore-mark-restore ()
  "Restore the session on this row, not muted, and move down.
On a group heading, restore every session of the group and move to the
next heading.  A directory that no longer exists is refused with a user
error."
  (interactive)
  (agent-shell-overview-sessions--restore-check-directory)
  (agent-shell-overview-sessions--restore-set 'restore))

(defun agent-shell-overview-sessions-restore-mark-park ()
  "Restore the session on this row muted, and move down.
On a group heading, park every session of the group and move to the
next heading.  A directory that no longer exists is refused with a user
error."
  (interactive)
  (agent-shell-overview-sessions--restore-check-directory)
  (agent-shell-overview-sessions--restore-set 'park))

(defun agent-shell-overview-sessions-restore-mark-shelve ()
  "Shelve the session on this row in this Emacs and move down.
On a group heading, shelve every session of the group and move to the
next heading."
  (interactive)
  (agent-shell-overview-sessions--restore-set 'shelve))

(defun agent-shell-overview-sessions-restore-mark-drop ()
  "Drop the session on this row from its sessions file and move down.
On a group heading, drop every session of the group and move to the
next heading."
  (interactive)
  (agent-shell-overview-sessions--restore-set 'drop))

(defun agent-shell-overview-sessions-restore-mark-default ()
  "Give the session on this row its default action and move down.
On a group heading, give every session of the group its own and move to
the next heading.  See `agent-shell-overview-sessions-restore-mode'."
  (interactive)
  (agent-shell-overview-sessions--restore-set nil))

(defun agent-shell-overview-sessions-restore-later-all ()
  "Give every session the action `later', leaving them all in their file."
  (interactive)
  (dolist (session agent-shell-overview-sessions--restore-sessions)
    (puthash (plist-get session :session-id) 'later
             agent-shell-overview-sessions--restore-actions))
  (tabulated-list-print t))

(defun agent-shell-overview-sessions-restore-quit ()
  "Close the list and kill it, leaving every session in its file."
  (interactive)
  (quit-window t))

(defun agent-shell-overview-sessions-restore-execute ()
  "Restore, park, shelve and drop the sessions as their actions say.
The sessions to shelve join the sessions this Emacs shelved, unless one
with the same id is there already, and the sessions are saved.  Then
the sessions to shelve or drop leave the sessions file listed.  Then
the sessions to restore or park are started together, oldest started
first, those to park muted and those to restore not, each leaving the
sessions this Emacs shelved, if there, and the file right after it
starts, so the file always holds those not yet started.  A session
whose start signals a user error, as one whose agent has no config
does, stays in the file and the others still start; the final message
tells them.  The file is deleted once empty; sessions for later stay in
it.  At the end, even when a start fails, the sessions are saved and the
overview redrawn."
  (interactive)
  (let ((file agent-shell-overview-sessions--restore-file)
        (now (time-convert nil 'integer))
        start shelve drop failed)
    (dolist (session agent-shell-overview-sessions--restore-sessions)
      (pcase (agent-shell-overview-sessions--restore-action session)
        ('restore (push (agent-shell-overview-sessions--merge
                         session '(:muted nil :shelved nil))
                        start))
        ('park (push (agent-shell-overview-sessions--merge
                      session '(:muted t :shelved nil))
                     start))
        ('shelve (push session shelve))
        ('drop (push session drop))))
    (setq start (agent-shell-overview-sessions--by-started
                 (nreverse start)
                 (lambda (session) (plist-get session :started))))
    (setq shelve (nreverse shelve))
    (if (not (or start shelve drop))
        (message "No session to restore, park, shelve or drop")
      ;; Closed first: a started shell may take over the selected window.
      (quit-window t)
      (unwind-protect
          (progn
            (when shelve
              (dolist (session shelve)
                (unless (agent-shell-overview-sessions--shelved-session
                         (plist-get session :session-id))
                  (agent-shell-overview-sessions--shelved-add
                   (agent-shell-overview-sessions--shelved-plist session now))))
              (agent-shell-overview-sessions-save))
            (when (or shelve drop)
              (agent-shell-overview-sessions--drop
               file (mapcar (lambda (session) (plist-get session :session-id))
                            (append shelve drop))))
            (dolist (session start)
              (let ((id (plist-get session :session-id)))
                (condition-case err
                    (progn
                      (agent-shell-overview-sessions-start session)
                      (agent-shell-overview-sessions--shelved-remove id)
                      (agent-shell-overview-sessions--drop file (list id)))
                  (user-error
                   (push (cons session (error-message-string err)) failed))))))
        (agent-shell-overview-sessions--save-safely)
        (with-demoted-errors "Redrawing the agent shell overview: %S"
          (agent-shell-overview-refresh)))
      (let* ((started (seq-remove (lambda (session) (assq session failed)) start))
             (parked (seq-count (lambda (session) (plist-get session :muted)) started))
             (restored (- (length started) parked)))
        (message "Restored %d agent shell%s, parked %d, shelved %d, dropped %d%s"
                 restored (if (= restored 1) "" "s")
                 parked (length shelve) (length drop)
                 (if failed
                     (concat "; not started: "
                             (mapconcat #'cdr (nreverse failed) "; "))
                   ""))))))

(defvar-keymap agent-shell-overview-sessions-restore-mode-map
  :doc "Keymap of `agent-shell-overview-sessions-restore-mode'."
  :parent tabulated-list-mode-map
  "m" #'agent-shell-overview-sessions-restore-mark-restore
  "p" #'agent-shell-overview-sessions-restore-mark-park
  "s" #'agent-shell-overview-sessions-restore-mark-shelve
  "d" #'agent-shell-overview-sessions-restore-mark-drop
  "u" #'agent-shell-overview-sessions-restore-mark-default
  "U" #'agent-shell-overview-sessions-restore-later-all
  "x" #'agent-shell-overview-sessions-restore-execute
  "q" #'agent-shell-overview-sessions-restore-quit
  ;; These would replace the header line with column titles.
  "<remap> <tabulated-list-widen-current-column>" #'ignore
  "<remap> <tabulated-list-narrow-current-column>" #'ignore)

(define-derived-mode agent-shell-overview-sessions-restore-mode tabulated-list-mode
  "Agent Restore"
  "Major mode of the sessions saved by an exited Emacs.
\\<agent-shell-overview-sessions-restore-mode-map>
The first column says what \\[agent-shell-overview-sessions-restore-execute] \
does with each session: `restore' resumes
it, `park' resumes it muted, `shelve' moves it to the sessions this
Emacs shelved without starting it, `drop' removes it from the sessions
file, and `later' leaves it there, to be offered again.  An open session
starts with `park' when muted and `restore' otherwise, or `later' when
its directory no longer exists; a shelved session starts with `shelve'.
Applying the actions unchanged thus resumes the open sessions, muted if
they were, and keeps the shelved ones shelved, now in this Emacs.

Type \\[agent-shell-overview-sessions-restore-mark-restore], \
\\[agent-shell-overview-sessions-restore-mark-park], \
\\[agent-shell-overview-sessions-restore-mark-shelve] or \
\\[agent-shell-overview-sessions-restore-mark-drop] to choose the action \
of a session, \\[agent-shell-overview-sessions-restore-mark-default] to give
it back its default one, \
\\[agent-shell-overview-sessions-restore-later-all] to leave them all for
later, \\[agent-shell-overview-sessions-restore-quit] to cancel, and \
\\[revert-buffer] to read the sessions file again.
The sessions are grouped by directory; on the heading of a group, the
keys choosing an action apply it to every session of the group.

\\{agent-shell-overview-sessions-restore-mode-map}"
  (setq tabulated-list-padding 1)
  (setq tabulated-list-sort-key nil)
  (setq tabulated-list-groups #'agent-shell-overview-sessions--restore-groups)
  (setq-local revert-buffer-function #'agent-shell-overview-sessions--restore-revert))

(defun agent-shell-overview-sessions--restore (quiet)
  "List the sessions saved by an exited Emacs, see the command of that name.
QUIET non-nil gives no message when there is no session to restore.
Return the list buffer, or nil when there is none."
  (let* ((files (agent-shell-overview-sessions--exited-files))
         (file (if (cdr files)
                   (agent-shell-overview-sessions--choose-exited-file files)
                 (caar files)))
         (buffer (and file (get-buffer-create
                            agent-shell-overview-sessions--restore-buffer))))
    (when buffer
      (with-current-buffer buffer
        (agent-shell-overview-sessions-restore-mode)
        (setq agent-shell-overview-sessions--restore-file file)
        (agent-shell-overview-sessions--restore-populate))
      (unless (buffer-local-value 'agent-shell-overview-sessions--restore-sessions buffer)
        (kill-buffer buffer)
        (setq buffer nil)))
    (if buffer
        (pop-to-buffer buffer)
      (unless quiet
        (message "No agent shell session to restore")))
    buffer))

(defun agent-shell-overview-sessions-restore ()
  "List the agent shell sessions saved by an exited Emacs, to restore them.
Each Emacs saves its own sessions, open and shelved; those of an Emacs
still running, this one included, are never offered.  When several
exited Emacs left sessions, ask which one, newest first.  Sessions
already open here are left out.  Each session has an action, shown in
the first column: `restore' resumes it in its directory, `park' resumes
it muted, `shelve' moves it to the sessions this Emacs shelved, `drop'
removes it from the file, and `later' leaves it there, to be offered
again.  See `agent-shell-overview-sessions-restore-mode'."
  (interactive)
  (agent-shell-overview-sessions--restore nil))

(defun agent-shell-overview-sessions--offer-restore ()
  "Offer the sessions of an exited Emacs once, quietly.
See `agent-shell-overview-sessions-restore-at-startup'."
  (remove-hook 'emacs-startup-hook #'agent-shell-overview-sessions--offer-restore)
  (remove-hook 'server-after-make-frame-hook #'agent-shell-overview-sessions--offer-restore)
  (unless agent-shell-overview-sessions--offered
    (setq agent-shell-overview-sessions--offered t)
    (when agent-shell-overview-sessions-mode
      (with-demoted-errors "Offering the agent shell sessions to restore: %S"
        (agent-shell-overview-sessions--restore t)))))

(defun agent-shell-overview-sessions--schedule-offer ()
  "Offer the sessions to restore at the end of startup, or in the first frame.
It is done once, at the end of startup while Emacs starts, in the first
frame of a daemon that has none, and else at once.  See
`agent-shell-overview-sessions-restore-at-startup'."
  (unless agent-shell-overview-sessions--offered
    (cond ((not after-init-time)
           (add-hook 'emacs-startup-hook #'agent-shell-overview-sessions--offer-restore))
          ((and (daemonp)
                (not (seq-some (lambda (frame) (eq (frame-visible-p frame) t))
                               (frame-list))))
           (add-hook 'server-after-make-frame-hook
                     #'agent-shell-overview-sessions--offer-restore))
          (t (agent-shell-overview-sessions--offer-restore)))))

;;;; Mode

(defconst agent-shell-overview-sessions--state
  '(shelved "⏸" "Shelved" agent-shell-overview-dim agent-shell-overview-dim)
  "The state of the rows of the shelved sessions in the overview.")

(defconst agent-shell-overview-sessions--menu-items
  '(["Shelve" agent-shell-overview-sessions-shelve]
    ["Restore sessions of an exited Emacs" agent-shell-overview-sessions-restore])
  "The items of `agent-shell-overview-menu' of the sessions mode.")

(defvar agent-shell-overview-sessions--previous-start-time nil
  "The `agent-shell-overview-start-time-function' before the sessions mode.")

(defvar agent-shell-overview-sessions--added-state nil
  "Non-nil when the sessions mode added its state to the overview.")

(defvar agent-shell-overview-sessions--previous-key nil
  "The own binding of the key of the sessions mode before the mode took it.
The key is that of `agent-shell-overview-sessions-shelve' in
`agent-shell-overview-mode-map'.  It is nil when the map had no binding
of its own there.")

(defun agent-shell-overview-sessions--own-key ()
  "Return the own binding of `Z' in `agent-shell-overview-mode-map', or nil.
It is nil when the key is unbound, or bound as in the parent keymap
alone."
  (let ((binding (keymap-lookup agent-shell-overview-mode-map "Z"))
        (parent (keymap-parent agent-shell-overview-mode-map)))
    (unless (and parent (equal binding (keymap-lookup parent "Z")))
      binding)))

(defun agent-shell-overview-sessions--enable ()
  "Add the state, hooks, key and menu items of the sessions mode."
  (unless (assq (car agent-shell-overview-sessions--state) agent-shell-overview-states)
    (setq agent-shell-overview-states
          (append agent-shell-overview-states
                  (list agent-shell-overview-sessions--state))
          agent-shell-overview-sessions--added-state t))
  (add-hook 'agent-shell-overview-entry-functions #'agent-shell-overview-sessions--entries)
  (add-hook 'agent-shell-overview-mute-functions #'agent-shell-overview-sessions--save-safely)
  (add-hook 'agent-shell-overview-topic-functions #'agent-shell-overview-sessions--save-safely)
  ;; After the overview has registered the shell, so that it is redrawn.
  (add-hook 'agent-shell-mode-hook #'agent-shell-overview-sessions--setup 90)
  (unless (eq agent-shell-overview-start-time-function
              #'agent-shell-overview-sessions--shell-start-time)
    (setq agent-shell-overview-sessions--previous-start-time
          agent-shell-overview-start-time-function
          agent-shell-overview-start-time-function
          #'agent-shell-overview-sessions--shell-start-time))
  (add-hook 'kill-emacs-hook #'agent-shell-overview-sessions--save-safely)
  (agent-shell-overview-sessions--stamp-live-shells)
  (dolist (buffer (match-buffers '(derived-mode . agent-shell-mode)))
    (with-current-buffer buffer
      (agent-shell-overview-sessions--subscribe)))
  (let ((own (agent-shell-overview-sessions--own-key)))
    (unless (eq own #'agent-shell-overview-sessions-shelve)
      (setq agent-shell-overview-sessions--previous-key own)
      (keymap-set agent-shell-overview-mode-map "Z"
                  #'agent-shell-overview-sessions-shelve)))
  (dolist (item agent-shell-overview-sessions--menu-items)
    (easy-menu-remove-item agent-shell-overview-menu nil (aref item 0))
    (easy-menu-add-item agent-shell-overview-menu nil item "Kill"))
  (agent-shell-overview-sessions--redraw)
  (agent-shell-overview-sessions--save-safely)
  (when agent-shell-overview-sessions-restore-at-startup
    (agent-shell-overview-sessions--schedule-offer)))

(defun agent-shell-overview-sessions--disable ()
  "Remove what `agent-shell-overview-sessions--enable' added.
The sessions are saved a last time."
  (agent-shell-overview-sessions--save-safely)
  (when agent-shell-overview-sessions--added-state
    (setq agent-shell-overview-states
          (seq-remove (lambda (state)
                        (eq (car state) (car agent-shell-overview-sessions--state)))
                      agent-shell-overview-states)
          agent-shell-overview-sessions--added-state nil))
  (remove-hook 'agent-shell-overview-entry-functions #'agent-shell-overview-sessions--entries)
  (remove-hook 'agent-shell-overview-mute-functions #'agent-shell-overview-sessions--save-safely)
  (remove-hook 'agent-shell-overview-topic-functions #'agent-shell-overview-sessions--save-safely)
  (remove-hook 'agent-shell-mode-hook #'agent-shell-overview-sessions--setup)
  (when (eq agent-shell-overview-start-time-function
            #'agent-shell-overview-sessions--shell-start-time)
    (setq agent-shell-overview-start-time-function
          agent-shell-overview-sessions--previous-start-time))
  (setq agent-shell-overview-sessions--previous-start-time nil)
  (remove-hook 'kill-emacs-hook #'agent-shell-overview-sessions--save-safely)
  (remove-hook 'emacs-startup-hook #'agent-shell-overview-sessions--offer-restore)
  (remove-hook 'server-after-make-frame-hook #'agent-shell-overview-sessions--offer-restore)
  (dolist (buffer (match-buffers '(derived-mode . agent-shell-mode)))
    (with-current-buffer buffer
      (agent-shell-overview-sessions--unsubscribe)))
  (when (eq (agent-shell-overview-sessions--own-key) #'agent-shell-overview-sessions-shelve)
    (if agent-shell-overview-sessions--previous-key
        (keymap-set agent-shell-overview-mode-map "Z"
                    agent-shell-overview-sessions--previous-key)
      (keymap-unset agent-shell-overview-mode-map "Z" t)))
  (setq agent-shell-overview-sessions--previous-key nil)
  (dolist (item agent-shell-overview-sessions--menu-items)
    (easy-menu-remove-item agent-shell-overview-menu nil (aref item 0))))

;;;###autoload
(define-minor-mode agent-shell-overview-sessions-mode
  "Save the agent shell sessions, restore them, and shelve them.
Each Emacs saves its open and shelved sessions to its own file in
`agent-shell-overview-sessions-directory': when a shell starts, gets
its session, a title, a turn or a setting, is muted, given a topic or
killed, and when Emacs exits.
`agent-shell-overview-sessions-restore' lists those an exited Emacs
saved, to restore them; `agent-shell-overview-sessions-restore-at-startup'
offers them when Emacs starts.

\\<agent-shell-overview-mode-map>\\[agent-shell-overview-sessions-shelve] \
in the overview, also in its menu, shelves the shell
of the row at point, see `agent-shell-overview-sessions-shelve'.  The
shelved sessions are rows of the Parked group, in the state `shelved':
\\[agent-shell-overview-goto-keep] resumes one, \
\\[agent-shell-overview-kill] forgets it, \
\\[agent-shell-overview-set-topic] sets its topic, and
previewing it shows its latest transcript.

A configuration saves keys of its own with
`agent-shell-overview-sessions-save-functions', gets them back with
`agent-shell-overview-sessions-resume-functions', and chooses the agent
config resuming a session with
`agent-shell-overview-sessions-config-function'."
  :global t
  :group 'agent-shell-overview-sessions
  (if agent-shell-overview-sessions-mode
      (agent-shell-overview-sessions--enable)
    (agent-shell-overview-sessions--disable))
  (ignore-errors (agent-shell-overview-refresh)))

(provide 'agent-shell-overview-sessions)
;;; agent-shell-overview-sessions.el ends here
