;;;; cell.lisp --- voice-input-zig: the package this cell's definitions read in.
;;;;
;;;; Written by new-cell. The cell's code is voice-input-zig.lisp beside it, in
;;;; (in-package #:marzv1one-voice-input-zig); a (define-cell voice-input-zig ...) there declares its
;;;; commands, tools and settings: (help :cells).

(defpackage #:marzv1one-voice-input-zig
  (:use #:cl #:nodecode.kernel #:nodecode.evolved))

(in-package #:marzv1one-voice-input-zig)

(define-peripheral voice-input-zig :not-running t)
