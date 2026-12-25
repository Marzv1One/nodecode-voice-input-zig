;;;; marzv1one-voice-input-zig.asd --- a cell the organism made, its definitions one per file. Generated at each definition; edit freely, the component list is the load order.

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
