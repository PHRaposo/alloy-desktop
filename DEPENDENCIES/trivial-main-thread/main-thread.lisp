(in-package #:trivial-main-thread)

(defvar *main-runner-running-p* NIL)
(defvar *task-queue* (make-array 32 :fill-pointer 0))
(defvar *task-lock* (bt:make-lock "MAIN-THREAD-TASK-LOCK"))
(defvar *task-cvar* (bt:make-condition-variable :name "MAIN-THREAD-CONDITION"))
(defvar *on-error* :interactive)

(defun find-main-thread ()
  (or
   #+sbcl (sb-thread:main-thread)
   #+ecl (find 'si:top-level (bt:all-threads) :from-end T :key #'mp:process-name)
   #+clasp (find 'si:top-level (bt:all-threads) :from-end T :key #'mp:process-name)
   #+ccl ccl::*initial-process*
   ;; https://github.com/rtoy/cmucl/blob/master/src/code/multi-proc.lisp#L1530 suggests this should be reliable
   #+cmucl (find "Initial" mp:*all-processes* :test #'equal :key #'mp:process-name)
   #+allegro (find "Initial Lisp Listener" mp:*all-processes* :test #'equal :key #'mp:process-name)
   #+mkcl (find "Initial" (mt:all-threads) :test #'equal :key #'mt:thread-name)
   #+lispworks mp:*main-process*
   (progn (warn "Couldn't find main thread reliably, choosing last thread.")
          (car (last (bt:all-threads))))))

(defvar *main-thread* NIL)
#+ccl (defvar *housekeeping* NIL)

#+ccl (defun ensure-housekeeping ()
        (or (when (and *housekeeping* (bt:thread-alive-p *housekeeping*))
              *housekeeping*)
            (setf *housekeeping*
                  (bt:make-thread #'ccl::housekeeping-loop :name "housekeeping"))))

(defun main-thread ()
  (or *main-thread*
      (setf *main-thread* (find-main-thread))))

(defun main-thread-p (&optional (thread (bt:current-thread)))
  (eq thread (main-thread)))

(defun swap-main-thread (new-function)
  (if (main-thread-p)
      (funcall new-function)
      (let ((new-main (or #+ccl
                          (ensure-housekeeping)
                          NIL)))
        (unless (bt:thread-alive-p (main-thread))
          (error "The main thread seems to have died."))
        (bt:with-lock-held (*task-lock*)
          (flet ((thunk ()
                   (bt:condition-notify *task-cvar*)
                   #+ccl
                   (ccl:%set-toplevel
                    (lambda ()
                      (ccl:%set-toplevel NIL)
                      (funcall new-function)))
                   #+ccl (ccl:toplevel)
                   #-ccl (funcall new-function)))
            (bt:interrupt-thread (main-thread) #'thunk))
          (bt:condition-wait *task-cvar* *task-lock* :timeout 0.5))
        new-main)))

(defun main-error-handler (e)
  (etypecase *on-error*
    ((member :ignore NIL))
    ((member :interactive)
     (cond ((and (find-package "SWANK")
                 (symbol-value (find-symbol "*CONNECTIONS*" "SWANK")))
            (funcall (find-symbol "INVOKE-SLIME-DEBUGGER" "SWANK") e))
           ((and (find-package "SLYNK")
                 (symbol-value (find-symbol "*CONNECTIONS*" "SLYNK")))
            (funcall (find-symbol "INVOKE-SLY-DEBUGGER" "SLYNK") e))
           ((and (find-package "ORG.SHIRAKUMO.COMMANDER.SERVER")
                 (funcall (find-symbol "ACTIVE-CLIENT" "ORG.SHIRAKUMO.COMMANDER.SERVER")))
            (funcall (find-symbol "INVOKE-DEBUGGER" "ORG.SHIRAKUMO.COMMANDER.SERVER") e))
           (T
            (let ((*on-error* :resignal))
              (main-error-handler e)))))
    ((member :resignal)
     (if (find-restart 'resignal-in-caller)
         (invoke-restart 'resignal-in-caller e)
         (invoke-debugger e)))
    ((member :quit) (uiop:quit 1))
    ((or symbol function) (funcall *on-error* e))))

(defun main-runner ()
  (setf *main-runner-running-p* T)
  (restart-case
      (handler-bind ((error #'main-error-handler))
        (let (tasks)
          (unwind-protect
               (loop (when (< 0 (length *task-queue*))
                       (setf tasks (bt:with-lock-held (*task-lock*)
                                     (shiftf *task-queue* (make-array 32 :fill-pointer 0))))
                       (dotimes (i (length tasks))
                         (let ((task (aref tasks i)))
                           (setf (car task)
                                 (restart-case (multiple-value-list (funcall (car task)))
                                   (resignal-in-caller (&optional e)
                                     :report "Fail the given task and re-signal the condition in the caller thread"
                                     e)
                                   (abort (&optional e)
                                     :report "Abort the given task and return no values."
                                     (declare (ignore e))
                                     NIL)))
                           (bt:condition-notify (cdr task)))))
                     (bt:with-lock-held (*task-lock*)
                       (bt:condition-wait *task-cvar* *task-lock* :timeout 0.5)))
            (dotimes (i (length tasks))
              (setf (aref tasks i) ()))
            (bt:with-lock-held (*task-lock*)
              (let ((tasks *task-queue*))
                (dotimes (i (length tasks))
                  (setf (aref tasks i) ()))))
            (setf *main-runner-running-p* NIL))))
    (stop-main-runner (&optional value)
      :report "Exit the main thread loop"
      value)))

(defun start-main-runner ()
  (when *main-runner-running-p*
    (error "Main runner seems to already be running!"))
  (swap-main-thread #'main-runner))

(defun stop-main-runner (&optional return)
  (cond ((main-thread-p)
         (invoke-restart 'stop-main-runner return))
        ((and *main-runner-running-p* (bt:thread-alive-p (main-thread)))
         (bt:interrupt-thread (main-thread) (lambda () (invoke-restart 'stop-main-runner return)))
         #+ccl (when (and *housekeeping* (bt:thread-alive-p *housekeeping*))
                 (bt:destroy-thread *housekeeping*)))
        (T
         (error "Main runner is not running!"))))

(defun ensure-main-runner ()
  (unless *main-runner-running-p*
    (start-main-runner)))

(defun vector-push-safely (el vector)
  (when (<= (array-total-size vector) (fill-pointer vector))
    (let ((new (make-array (* 2 (array-total-size vector)) :fill-pointer (fill-pointer vector))))
      (replace new vector)
      (setf vector new)))
  (vector-push el vector)
  (values vector (1- (length vector))))

(defun call-in-main-thread (function &key blocking)
  (cond ((main-thread-p)
         (funcall function))
        (T
         (ensure-main-runner)
         (let ((cvar (bt:make-condition-variable))
               (lock (bt:make-lock)))
           (multiple-value-bind (vector i)
               (bt:with-lock-held (*task-lock*)
                 (multiple-value-bind (vector i) (vector-push-safely (cons function cvar) *task-queue*)
                   (setf *task-queue* vector)
                   (values vector i)))
             (bt:condition-notify *task-cvar*)
             (when blocking
               (loop for result = (car (aref vector i))
                     do (typecase result
                          (error
                           (error result))
                          (warning
                           (warn result)
                           (return (values)))
                          (condition
                           (signal result)
                           (return (values)))
                          (list
                           (return (values-list result))))
                        (restart-case
                            (bt:with-lock-held (lock)
                              (bt:condition-wait cvar lock :timeout 0.5))
                          (abort (&optional c)
                            :report "Abort waiting and try to stop the main thread task."
                            (bt:interrupt-thread (main-thread) #'invoke-restart 'resignal-in-caller c)
                            (return (values)))
                          (break ()
                            :report "Invoke break in the main thread."
                            (bt:interrupt-thread (main-thread) #'break))))))))))

(defmacro with-body-in-main-thread ((&key blocking) &body body)
  `(call-in-main-thread (lambda () ,@body) :blocking ,blocking))
