;;;; marzv1one-voice-input-zig.asd --- a cell the organism made: cell.lisp, its package, then its code; edit freely, the component list is the load order.

(defsystem "marzv1one-voice-input-zig"
  :description
  "Stream dictation into the prompt with the Zig realtime-stt CLI"
  :class
  nodecode.kernel:layer
  :depends-on
  ("nodecode")
  :serial
  t
  :components
  ((:file "cell") (:file "voice-input-zig")))
