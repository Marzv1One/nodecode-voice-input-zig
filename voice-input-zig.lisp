;;;; voice-input-zig.lisp --- Stream dictation into the prompt with the Zig realtime-stt CLI
;;;;
;;;; The cell's code, in the order it loads: cell.lisp declares the package
;;;; it reads in. Folded by fold-cell from one file per definition.

(in-package #:marzv1one-voice-input-zig)

(defstruct (%take (:constructor %make-take))
  session-id process reader watchdog
  (stop-lock (bt:make-lock "voice-input-zig stop"))
  started argv log max-seconds
  (transcript (make-array 0 :element-type 'character :adjustable t :fill-pointer 0))
  (appended 0)
  done stop-requested exit-code error)

(defvar *takes* (make-hash-table :test 'equal)
  "Active and finished takes, keyed by Nodecode session id.")

(defvar *lock* (bt:make-lock "voice-input-zig state"))

(defvar *stop-files* (make-hash-table :test 'eq))

(defun %take-stop-file (take)
  (bt:with-lock-held (*lock*) (gethash take *stop-files*)))

(defun %set-take-stop-file (take path)
  (bt:with-lock-held (*lock*)
    (if path
        (setf (gethash take *stop-files*) path)
        (remhash take *stop-files*)))
  path)

(defun %trim (value)
  (string-trim '(#\Space #\Tab #\Newline #\Return)
               (if (stringp value) value (princ-to-string (or value "")))))

(defun %ends-with (string suffix)
  (let ((n (length string)) (m (length suffix)))
    (and (>= n m) (string= string suffix :start1 (- n m)))))

(defun %env-name-p (string)
  (and (plusp (length string))
       (not (char<= #\0 (char string 0) #\9))
       (every (lambda (char)
                (or (char<= #\A char #\Z) (char<= #\0 char #\9)
                    (char= char #\_)))
              string)))

(defun %from-env (name)
  (let ((value (and (%env-name-p name) (uiop:getenv name))))
    (values value (if value (format nil "env ~A" name)
                      (format nil "env ~A (unset)" name)))))

(defun %resolve-api-key (value)
  "Return KEY, SOURCE, PASS-TO-CLI. Blank leaves the key to the CLI's environment."
  (let ((value (%trim value)))
    (cond
      ((zerop (length value))
       (multiple-value-bind (key source) (%from-env "OPENROUTER_API_KEY")
         (values key source nil)))
      ((and (>= (length value) 3) (char= (char value 0) #\$)
            (char= (char value 1) #\{) (%ends-with value "}"))
       (multiple-value-bind (key source) (%from-env (subseq value 2 (1- (length value))))
         (values key source t)))
      ((char= (char value 0) #\$)
       (multiple-value-bind (key source) (%from-env (subseq value 1))
         (values key source t)))
      ((and (%env-name-p value) (uiop:getenv value))
       (multiple-value-bind (key source) (%from-env value)
         (values key source t)))
      (t (values value "field" t)))))

(defun %integer-setting (name fallback)
  (let ((value (setting name)))
    (cond ((integerp value) value)
          ((stringp value) (or (ignore-errors (parse-integer (%trim value))) fallback))
          (t fallback))))

(defun %bundled-cli ()
  "Executable produced by the Zig project bundled beside this cell file."
  (namestring
   (merge-pathnames
    #+win32 "realtime-stt/zig-out/bin/realtime-stt.exe"
    #-win32 "realtime-stt/zig-out/bin/realtime-stt"
    (cell-directory "voice-input-zig"))))

(defun %configured-cli ()
  "Configured CLI path, or the executable built from the bundled source."
  (let ((cli (%trim (setting :cli))))
    (if (plusp (length cli)) cli (%bundled-cli))))

(defun %options-from-settings ()
  (list :cli (%configured-cli)
        :device (%trim (setting :device))
        :input (%trim (setting :input))
        :ffmpeg (%trim (setting :ffmpeg))
        :stop-file (%trim (setting :stop-file))
        :sample-rate (%integer-setting :sample-rate 16000)
        :language (%trim (setting :language))
        :context-bias (remove-if (lambda (term) (zerop (length (%trim term))))
                                 (mapcar #'%trim (or (setting :context-bias) '())))
        :delay (%integer-setting :delay 0)
        :chunk-bytes (%integer-setting :chunk-bytes 3200)
        :realtime (and (setting :realtime) t)
        :binary (and (setting :binary) t)
        :endpoint (%trim (setting :endpoint))
        :api-key (setting :api-key)
        :verbose (and (setting :verbose) t)
        :max-seconds (%integer-setting :max-seconds 300)))

(defun %validate-options (options)
  (let ((device (getf options :device))
        (input (getf options :input))
        (rate (getf options :sample-rate))
        (chunk (getf options :chunk-bytes))
        (delay (getf options :delay))
        (biases (getf options :context-bias)))
    (cond
      ((zerop (length (getf options :cli))) "Set cli to the realtime-stt executable.")
      ((and (zerop (length device)) (zerop (length input)))
       "Set device for microphone capture, or blank it and set input to a raw PCM file.")
      ((and (plusp (length device)) (plusp (length input)))
       "device and input are mutually exclusive, as --capture and FILE are in the CLI.")
      ((and (plusp (length device)) (getf options :realtime))
       "realtime is only for file input; blank device before enabling it.")
      ((and (plusp (length device)) (zerop (length (getf options :ffmpeg))))
       "Set ffmpeg to the FFmpeg executable used for capture.")
      ((or (< rate 8000) (> rate 48000)) "sample-rate must be 8000..48000.")
      ((or (< chunk 2) (> chunk 16777216) (oddp chunk))
       "chunk-bytes must be even, at least 2, and at most 16777216.")
      ((not (or (zerop delay) (= delay 2400)
                (and (<= 80 delay 1200) (zerop (mod delay 80)))))
       "delay must be 0 (CLI default), 80..1200 in steps of 80, or 2400.")
      ((> (length biases) 100) "context-bias accepts at most 100 terms.")
      ((find-if (lambda (term) (> (length term) 200)) biases)
       "Each context-bias term must be at most 200 characters.")
      ((and (getf options :max-seconds)
            (not (or (zerop (getf options :max-seconds))
                     (>= (getf options :max-seconds) 5))))
       "max-seconds must be 0 (no guard) or at least 5."))))

(defun %build-arguments (options)
  "Pure settings -> argv conversion. Answers (values ARGV NIL) or (values NIL ERROR)."
  (let ((validation (%validate-options options)))
    (when validation (return-from %build-arguments (values nil validation))))
  (multiple-value-bind (key source pass-to-cli)
      (%resolve-api-key (getf options :api-key))
    (unless key
      (return-from %build-arguments
        (values nil (format nil "No API key (~A). Set api-key or OPENROUTER_API_KEY." source))))
    (let* ((device (getf options :device))
           (input (getf options :input))
           (language (getf options :language))
           (endpoint (getf options :endpoint))
           (delay (getf options :delay))
           (argv
             (append
              (list (getf options :cli))
              (when (plusp (length device))
                (list "--capture" device "--ffmpeg" (getf options :ffmpeg)))
              (list "--sample-rate" (write-to-string (getf options :sample-rate))
                    "--chunk-bytes" (write-to-string (getf options :chunk-bytes)))
              (when (plusp (length language)) (list "--language" language))
              (loop for term in (getf options :context-bias)
                    append (list "--context-bias" term))
              (when (plusp delay) (list "--delay" (write-to-string delay)))
              (when (getf options :realtime) (list "--realtime"))
              (when (getf options :binary) (list "--binary"))
              (when (plusp (length endpoint)) (list "--endpoint" endpoint))
              (when (plusp (length (getf options :stop-file)))
                (list "--stop-file" (getf options :stop-file)))
              (when pass-to-cli (list "--api-key" key))
              (when (getf options :verbose) (list "--verbose"))
              (when (plusp (length input)) (list "--" input)))))
      (values argv nil))))

(defun %redacted-arguments (argv)
  (let ((copy (copy-list argv)) (redact-next nil))
    (mapcar (lambda (argument)
              (if redact-next
                  (progn (setf redact-next nil) "***")
                  (progn
                    (when (equal argument "--api-key") (setf redact-next t))
                    argument)))
            copy)))

(defun %status-key (session-id)
  (format nil "marzv1one-voice-input-zig/~A" session-id))

(defun %take-text (take)
  (let ((vector (%take-transcript take)))
    (coerce (subseq vector 0 (fill-pointer vector)) 'string)))

(defun %one-line-tail (text &optional (limit 140))
  (let* ((tail (subseq text (max 0 (- (length text) limit))))
         (clean (substitute #\Space #\Newline tail)))
    (substitute #\Space #\Return clean)))

(defun %publish (take)
  (multiple-value-bind (text appended done stop-requested exit-code error)
      (bt:with-lock-held (*lock*)
        (values (%take-text take) (%take-appended take) (%take-done take)
                (%take-stop-requested take) (%take-exit-code take) (%take-error take)))
    (let* ((remaining (- (length text) appended))
           (state (cond (error "failed")
                        (done (format nil "finished~@[ exit ~D~]" exit-code))
                        (stop-requested "stopping")
                        (t "live")))
           (tail (%one-line-tail text))
           (message (format nil "voice-zig ~A: ~D/~D chars~@[: ~A~]~A"
                            state appended (length text)
                            (plusp (length tail)) tail
                            (if (plusp remaining)
                                (format nil " — Alt+V appends ~D" remaining) ""))))
      (if (plusp remaining)
          (nle:status-row message :key (%status-key (%take-session-id take))
                          :session-id (%take-session-id take)
                          :run "/voice-zig append" :verb "append")
          (nle:status-row message :key (%status-key (%take-session-id take))
                          :session-id (%take-session-id take))))))

(defun %clear-status (take)
  (nle:status-row nil :key (%status-key (%take-session-id take))
                  :session-id (%take-session-id take)))

(defun %log-tail (path)
  (ignore-errors
    (let ((text (uiop:read-file-string path :external-format :utf-8)))
      (string-trim '(#\Newline #\Return #\Space)
                   (subseq text (max 0 (- (length text) 700)))))))

(defun %reader (take)
  (let ((pending 0))
    (unwind-protect
         (handler-case
             (progn
               (let ((input (uiop:process-info-output (%take-process take))))
                 (loop for char = (read-char-no-hang input nil :eof)
                       until (eq char :eof)
                       do (cond
                            (char
                             (bt:with-lock-held (*lock*)
                               (vector-push-extend char (%take-transcript take)))
                             (incf pending)
                             (when (or (char= char #\Newline) (>= pending 24))
                               (%publish take)
                               (setf pending 0)))
                            ((plusp pending)
                             ;; Flush a short delta as soon as the pipe is idle;
                             ;; do not wait for a newline or another token.
                             (%publish take)
                             (setf pending 0)
                             (sleep 0.02))
                            (t (sleep 0.02)))))
               (when (plusp pending) (%publish take))
               (let* ((code (uiop:wait-process (%take-process take)))
                      (log (and (not (zerop code)) (%log-tail (%take-log take)))))
                 (bt:with-lock-held (*lock*)
                   (setf (%take-exit-code take) code))
                 (when (and (not (zerop code))
                            (not (bt:with-lock-held (*lock*) (%take-stop-requested take))))
                   (bt:with-lock-held (*lock*)
                     (setf (%take-error take)
                           (format nil "CLI exited ~D~@[: ~A~]" code
                                   (and log (plusp (length log))) log))))))
           (error (condition)
             (bt:with-lock-held (*lock*)
               (setf (%take-error take) (princ-to-string condition)))
             (ignore-errors (%request-stop take :urgent t))))
      (ignore-errors (close (uiop:process-info-output (%take-process take))))
      (ignore-errors (delete-file (%take-stop-file take)))
      (%set-take-stop-file take nil)
      (bt:with-lock-held (*lock*) (setf (%take-done take) t))
      (%publish take))))

(defun %kill-tree (process)
  #+win32
  (ignore-errors
    (uiop:run-program
     (list "taskkill" "/PID" (write-to-string (sb-ext:process-pid process)) "/T" "/F")
     :output :string :error-output :string :ignore-error-status t))
  #-win32
  (ignore-errors (uiop:terminate-process process :urgent t)))

(defun %request-stop (take &key urgent)
  (bt:with-lock-held (*lock*) (setf (%take-stop-requested take) t))
  (bt:with-lock-held ((%take-stop-lock take))
    (let ((process (%take-process take)))
      (when (and process (uiop:process-alive-p process))
        (if urgent
            (%kill-tree process)
            (progn
              (ignore-errors (when (probe-file (%take-stop-file take))
                               (delete-file (%take-stop-file take))))
              (handler-case
                  (with-open-file (out (%take-stop-file take)
                                       :direction :output :if-exists :supersede)
                    (write-line "stop" out))
                (error () (%kill-tree process)))
              (loop repeat 50 while (uiop:process-alive-p process)
                    do (sleep 0.1))
              (when (uiop:process-alive-p process) (%kill-tree process))))))))

(defun %join-reader (take)
  (let ((reader (%take-reader take)))
    (when reader (ignore-errors (bt:join-thread reader)))))

(defun %await-done (take &optional (seconds 10))
  (loop repeat (ceiling seconds 0.1)
        when (bt:with-lock-held (*lock*) (%take-done take)) do (return t)
        do (sleep 0.1)
        finally (return (bt:with-lock-held (*lock*) (%take-done take)))))

(defun %watchdog (take)
  (loop
    (sleep 0.5)
    (when (bt:with-lock-held (*lock*) (%take-done take)) (return))
    (when (and (plusp (%take-max-seconds take))
               (>= (- (get-universal-time) (%take-started take))
                   (%take-max-seconds take)))
      (%request-stop take)
      (return))))

(defun %log-path ()
  (merge-pathnames
   (format nil "voice-zig-~D-~D.log" (get-universal-time) (random 100000))
   (uiop:temporary-directory)))

(defun %stop-path ()
  (merge-pathnames
   (format nil "voice-zig-~D-~D.stop" (get-universal-time) (random 100000))
   (uiop:temporary-directory)))

(defun %start (session-id)
  (multiple-value-bind (argv problem) (%build-arguments (%options-from-settings))
    (when problem (return-from %start problem))
    (let ((existing (bt:with-lock-held (*lock*) (gethash session-id *takes*))))
      (when existing
        (if (not (bt:with-lock-held (*lock*) (%take-done existing)))
            (return-from %start "Already capturing. /voice-zig stop appends the remainder; /voice-zig cancel discards.")
            (multiple-value-bind (text appended)
                (bt:with-lock-held (*lock*)
                  (values (%take-text existing) (%take-appended existing)))
              (when (> (length text) appended)
                (return-from %start
                  "The previous take has unappended text. /voice-zig append or /voice-zig cancel first."))
              (%join-reader existing)
              (%clear-status existing)
              (bt:with-lock-held (*lock*) (remhash session-id *takes*))))))
    (let* ((options (%options-from-settings))
           (stop-file (let ((path (let ((configured (getf options :stop-file)))
                                    (if (plusp (length configured)) configured (%stop-path)))))
                        (ignore-errors (when (probe-file path) (delete-file path)))
                        path))
           (argv (if (plusp (length (getf options :stop-file)))
                     argv
                     (append argv (list "--stop-file" (namestring stop-file)))))
           (log (%log-path))
           (take (%make-take :session-id session-id :started (get-universal-time)
                             :argv argv :log log :max-seconds (getf options :max-seconds)))
           (process
             (handler-case
                 (uiop:launch-program argv :input nil :output :stream
                                      :error-output log :external-format :utf-8)
               (error (condition)
                 (return-from %start (format nil "Could not launch realtime-stt: ~A" condition))))))
      (%set-take-stop-file take stop-file)
      (setf (%take-process take) process)
      (bt:with-lock-held (*lock*) (setf (gethash session-id *takes*) take))
      (%publish take)
      (setf (%take-reader take)
            (bt:make-thread (lambda () (%reader take))
                            :name (format nil "voice-input-zig-reader-~A" session-id)))
      (when (plusp (%take-max-seconds take))
        (setf (%take-watchdog take)
              (bt:make-thread (lambda () (%watchdog take))
                              :name (format nil "voice-input-zig-guard-~A" session-id))))
      (sleep 0.2)
      (if (bt:with-lock-held (*lock*) (%take-done take))
          (format nil "Capture finished. /voice-zig append delivers the text; /voice-zig status shows details.")
          (format nil "Capturing; live text is in the status row. Tab or /voice-zig append adds new batches; /voice-zig stop appends the remainder."
                  )))))

(defun %find-take (session-id)
  (bt:with-lock-held (*lock*) (gethash session-id *takes*)))

(defun %append (take)
  (multiple-value-bind (new total)
      (bt:with-lock-held (*lock*)
        (let* ((text (%take-text take))
               (start (%take-appended take))
               (new (subseq text start)))
          (setf (%take-appended take) (length text))
          (values new (length text))))
    (%publish take)
    (cond
      ((zerop (length new))
       (format nil "No unappended text (~D characters captured)." total))
      ((member :draft nle:*slash-effects*)
       (values (format nil "Appended ~D new characters." (length new)) nil
               (list (list :draft new :how :append))))
      (t new))))

(defun %stop (take)
  (unless (bt:with-lock-held (*lock*) (%take-done take))
    (%request-stop take)
    (unless (%await-done take)
      (%request-stop take :urgent t)
      (%await-done take 3)))
  (%join-reader take)
  (multiple-value-bind (text dialog effects) (%append take)
    (%clear-status take)
    (values text dialog effects)))

(defun %cancel (take)
  (%request-stop take :urgent t)
  (%await-done take 3)
  (%join-reader take)
  (%clear-status take)
  (let ((discarded (bt:with-lock-held (*lock*)
                     (- (fill-pointer (%take-transcript take)) (%take-appended take)))))
    (bt:with-lock-held (*lock*) (remhash (%take-session-id take) *takes*))
    (format nil "Capture canceled; discarded ~D unappended characters." discarded)))

(defun %stop-all ()
  (let ((takes (bt:with-lock-held (*lock*)
                 (loop for take being the hash-values of *takes* collect take))))
    (dolist (take takes)
      (%request-stop take :urgent t)
      (%await-done take 3)
      (%join-reader take)
      (%clear-status take))
    (bt:with-lock-held (*lock*) (clrhash *takes*))))

(defun %status (session-id)
  (let ((take (%find-take session-id)))
    (if (null take)
        (format nil "Idle.~%CLI: ~A~%device: ~A" (%configured-cli)
                (%trim (setting :device)))
        (multiple-value-bind (text appended done stop-requested exit-code error)
            (bt:with-lock-held (*lock*)
              (values (%take-text take) (%take-appended take) (%take-done take)
                      (%take-stop-requested take) (%take-exit-code take) (%take-error take)))
          (format nil "~A~%captured: ~D characters; appended: ~D; unappended: ~D~%exit: ~A~@[~%error: ~A~]~%log: ~A~%argv: ~S"
                  (cond (error "Failed") (done "Finished")
                        (stop-requested "Stopping")
                        (t (format nil "Capturing for ~Ds"
                                   (- (get-universal-time) (%take-started take)))))
                  (length text) appended (- (length text) appended)
                  (or exit-code "running") error (%take-log take)
                  (%redacted-arguments (%take-argv take)))))))

(defun %quoted (line)
  (let ((start (position #\" line)))
    (and start
         (let ((end (position #\" line :start (1+ start))))
           (and end (subseq line (1+ start) end))))))

(defun %devices ()
  (multiple-value-bind (out err)
      (uiop:run-program (list (%trim (setting :ffmpeg)) "-hide_banner"
                              "-list_devices" "true" "-f" "dshow" "-i" "dummy")
                        :output :string :error-output :string
                        :ignore-error-status t :external-format :utf-8)
    (declare (ignore out))
    (let* ((lines (mapcar (lambda (line) (string-right-trim '(#\Return) line))
                          (uiop:split-string (or err "") :separator '(#\Newline))))
           (count (length lines)) (devices '()))
      (loop for index from 0 below count
            for line = (nth index lines)
            when (search "(audio)" line)
              do (let ((name (%quoted line))
                       (alternate (and (< (1+ index) count)
                                       (search "Alternative name" (nth (1+ index) lines))
                                       (%quoted (nth (1+ index) lines)))))
                   (when name (push (list name alternate) devices))))
      (setf devices (nreverse devices))
      (if devices
          (with-output-to-string (stream)
            (write-line "Capture devices (put either name in device):" stream)
            (loop for (name alternate) in devices for index from 1
                  do (format stream "~D. ~A~%" index name)
                     (when alternate (format stream "   ~A~%" alternate))))
          "No audio capture devices found."))))

(defun %cli-help ()
  (multiple-value-bind (out err)
      (uiop:run-program (list (%configured-cli) "--help")
                        :output :string :error-output :string
                        :ignore-error-status t :external-format :utf-8)
    (if (plusp (length out)) out err)))

(defun %menu ()
  "voice-input-zig — stream the Zig realtime-stt CLI
/voice-zig start     start capture; live text appears in the status row
/voice-zig append    append exactly the new transcript batch (aliases: poll)
/voice-zig stop      stop capture and append the remainder (aliases: end, send)
/voice-zig cancel    stop and discard unappended text (alias: discard)
/voice-zig status    process state, counts, redacted argv and log
/voice-zig devices   list DirectShow capture devices
/voice-zig cli-help  show the wrapped CLI's own --help
Settings: /settings under voice-input-zig. Alt+V appends without replacing text.
Tab takes the live row only on an empty composer; with text, use Alt+V or
/voice-zig append. Workers cannot push composer effects automatically.")

(defun voice-zig (args session-id)
  "/voice-zig [start|append|stop|cancel|status|devices|cli-help] => stream dictation."
  (let* ((text (%trim args))
         (action (string-downcase (subseq text 0 (or (position #\Space text) (length text)))))
         (take (%find-take session-id)))
    (cond
      ((string= action "") (%menu))
      ((string= action "start") (%start session-id))
      ((member action '("append" "poll") :test #'string=)
       (if take (%append take) "No capture. /voice-zig start begins one."))
      ((member action '("stop" "end" "send") :test #'string=)
       (if take (%stop take) "Nothing to stop."))
      ((member action '("cancel" "discard") :test #'string=)
       (if take (%cancel take) "Nothing to cancel."))
      ((member action '("status" "state") :test #'string=) (%status session-id))
      ((member action '("devices" "list-devices") :test #'string=) (%devices))
      ((member action '("cli-help" "cli--help") :test #'string=) (%cli-help))
      ((string= action "help") (%menu))
      (t (format nil "Unknown action ~S.~%~A" action (%menu))))))

(define-cell voice-input-zig
  (:section ("voice-input-zig")
    ("cli" :path
     :default ""
     :doc "Blank uses the bundled realtime-stt/zig-out build; set an executable path to override")
    ("device" :string
     :default "@device_cm_{33D9A762-90C8-11D0-BD43-00A0C911CE86}\\wave_{29C9B88F-803F-469C-9BC5-F42479B0A877}"
     :doc "DirectShow capture device for --capture; blank it to use input instead")
    ("input" :string :default ""
     :doc "Optional positional raw PCM FILE; requires blank device; realtime optionally paces it")
    ("ffmpeg" :string :default "ffmpeg"
     :doc "FFmpeg executable passed through --ffmpeg during capture")
    ("stop-file" :string :default ""
     :doc "--stop-file PATH; blank allocates a unique per-take control file (recommended)")
    ("sample-rate" :integer :default 16000 :min 8000
     :doc "--sample-rate HZ, 8000..48000; PCM sample rate")
    ("language" :string :default ""
     :doc "--language CODE; blank omits the optional language hint")
    ("context-bias" :list :default nil
     :doc "--context-bias TERM repeated for each list item; up to 100 terms of 200 characters")
    ("delay" :integer :default 0 :min 0
     :doc "--delay MS: 0 omits it (CLI default), or 80..1200 in steps of 80, or 2400")
    ("chunk-bytes" :integer :default 3200 :min 2
     :doc "--chunk-bytes N; even PCM bytes per audio event, at most 16777216")
    ("realtime" :boolean :default nil
     :doc "--realtime; pace file input (requires blank device; invalid with --capture)")
    ("binary" :boolean :default nil
     :doc "--binary; send raw binary WebSocket frames instead of base64 JSON")
    ("endpoint" :string
     :default "wss://openrouter.ai/api/alpha/realtime?model=mistralai%2Fvoxtral-mini-transcribe-realtime-3"
     :doc "--endpoint URL; blank omits it and lets the CLI use its default")
    ("api-key" :secret :default ""
     :doc "--api-key KEY; blank uses OPENROUTER_API_KEY in the CLI environment; $NAME and ${NAME} are resolved")
    ("verbose" :boolean :default nil
     :doc "--verbose; include connection, event and byte-count diagnostics in the log")
    ("max-seconds" :integer :default 300 :min 0
     :doc "Cell-only auto-stop guard; 0 disables it, otherwise at least 5 seconds"))
  (:command "voice-zig" 'voice-zig
   :description "Stream Zig realtime-stt dictation: start, append batches, stop, cancel, status")
  (:start (lambda () (nle:on-stop #'%stop-all)))
  (:help "voice-input-zig" "Stream Zig realtime-stt text with live status and batch appends"
   "/voice-zig start launches the configured CLI and reads stdout character by character.
The Zig project is bundled in realtime-stt/; blank cli selects its zig-out build.
Build there with zig build -Doptimize=ReleaseSafe after copying or pulling the cell.
The live status row grows as text arrives. On this profile Alt+V, or
/voice-zig append, appends exactly the new batch without replacing existing
prompt text; Tab takes the row only when the composer is empty. /voice-zig stop
stops capture and appends the remainder. /voice-zig cancel discards unappended text.
Nodecode command effects are performed by the invoking shell only when a command
returns, and worker threads do not inherit *slash-effects*. Automatic composer
pushes from the reader are therefore not exposed by the public cell API. On
headless surfaces append answers the new text directly.
Settings cover cli, device (--capture), input (positional FILE), ffmpeg,
stop-file, sample-rate, language, context-bias, delay, chunk-bytes, realtime,
binary, endpoint, api-key, verbose, plus the cell's max-seconds guard.
/voice-zig cli-help runs the wrapped CLI's --help; /voice-zig devices lists
capture devices."))

(defmethod voice-input-zig-error-detail ((condition voice-input-zig-error))
  "Source home for the DETAIL reader generated by DEFINE-CELL."
  (slot-value condition 'detail))
