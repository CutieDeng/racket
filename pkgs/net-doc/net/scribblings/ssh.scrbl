#lang scribble/doc
@(require "common.rkt"
          (for-label net/ssh
                     racket/base
                     racket/contract))

@(define (rfc n) (hyperlink (format "https://www.rfc-editor.org/rfc/rfc~a" n) (format "RFC ~a" n)))

@title[#:tag "ssh" #:style 'toc]{SSH Clients and Servers}

@defmodule[net/ssh]{The @racketmodname[net/ssh] library implements the
SSH protocol, version 2 (@rfc[4251] to @rfc[4254], with OpenSSH's
extensions), for clients and servers. It is written in Racket, uses the
cryptography that is part of Racket, and runs no external program such
as @exec{ssh}.}

A client connects, runs a command, and copies a file:

@racketblock[
(define c (ssh-connect "example.com" #:user "me"))
(define-values (status out err) (ssh-run c "uname -a"))
(define s (ssh-open-sftp c))
(sftp-put-bytes s #"hello" "greeting.txt")
(ssh-client-close! c)
]

The library offers only algorithms that are considered safe today:
there are no SHA-1 signatures (@tt{ssh-rsa}), no CBC and 3DES ciphers,
and no switch to turn them on. A device that knows nothing else cannot
be reached; the error message lists the algorithms of both sides.

Connections, sessions, and streams are safe for use from several
threads. Killing or breaking a thread that uses a connection does not
make the connection unusable for others. Ports that belong to a
connection buffer their output, so use @racket[flush-output] when the
other side is to see it.

@local-table-of-contents[]

@; ----------------------------------------

@section[#:tag "ssh-client"]{Connecting}

@defproc[(ssh-connect [host string?]
                      [#:port port (integer-in 1 65535) 22]
                      [#:user user string? (code:line @#,elem{@envvar{USER} or @envvar{LOGNAME}})]
                      [#:identities identities (listof path-string?) (code:line @#,elem{see below})]
                      [#:passphrase passphrase (or/c #f string? bytes? (-> path-string? (or/c #f string? bytes?))) #f]
                      [#:agent agent (or/c boolean? path-string?) #t]
                      [#:pin pin (-> string? (or/c #f string?)) (lambda (device) #f)]
                      [#:on-touch on-touch (-> any) void]
                      [#:kerberos kerberos (or/c boolean? string?) #f]
                      [#:password password (or/c #f string? (-> exact-positive-integer? (or/c #f string?))) #f]
                      [#:interactive interactive (or/c #f procedure? interactive-credential?) #f]
                      [#:credentials credentials list? '()]
                      [#:known-hosts known-hosts (listof path-string?) (code:line @#,elem{see below})]
                      [#:new-host new-host (or/c 'refuse 'add (-> string? integer? any/c string? (or/c 'refuse 'add 'once))) 'refuse]
                      [#:through through (or/c #f ssh-client?) #f]
                      [#:timeout timeout (or/c #f (>/c 0)) 30]
                      [#:transport-config transport-config any/c #f]
                      [#:config config any/c (make-session-config)]
                      [#:on-banner on-banner (-> string? any) void]
                      [#:on-note on-note (-> string? any) void])
         ssh-client?]{

Connects to @racket[host] and logs in as @racket[user].

@bold{The server's key.} The key must be in one of the
@racket[known-hosts] files, which default to
@filepath{~/.ssh/known_hosts} and @filepath{/etc/ssh/ssh_known_hosts};
their format is OpenSSH's, including hashed names,
@litchar["@cert-authority"], and @litchar["@revoked"]. For a host that is not in them,
@racket[new-host] decides: @racket['refuse] raises
@racket[exn:fail:ssh:host-key], @racket['add] accepts the key and adds
it to the first file, and a procedure is called with the host, the
port, the key, and the key's fingerprint, and can also return
@racket['once] to accept the key without storing it. A key that differs
from the known one, or that is revoked, is always refused. A host at
another port than 22 is looked up with its port, and if it is not in the
files that way, without it; there, only an entry for the same key counts.

@bold{Ways to log in.} These are tried in the order below, as far as the
server takes them:

@itemlist[

 @item{@racket[credentials]: values made by @racket[key-credential],
       @racket[password-credential], @racket[interactive-credential],
       and @racket[gss-credential].}

 @item{@racket[kerberos]: when it is not @racket[#f], a ticket from the
       credential cache that @exec{kinit} fills. See
       @secref["ssh-kerberos"].}

 @item{@racket[agent]: the keys of an agent at the Unix socket
       @racket[agent], where @racket[#t] stands for the one at
       @envvar{SSH_AUTH_SOCK}, if there is any.}

 @item{@racket[identities]: private key files in OpenSSH's, PKCS #1,
       PKCS #8, or SEC 1 format. The default is those of
       @filepath{id_mldsa44_ed25519}, @filepath{id_mldsa87_p384},
       @filepath{id_ed25519}, @filepath{id_ecdsa}, @filepath{id_rsa},
       @filepath{id_ed25519_sk}, and @filepath{id_ecdsa_sk} that exist
       in @filepath{~/.ssh}, in this order. A certificate in
       @italic{file}@filepath{-cert.pub} is used together with the key
       in @italic{file}. An encrypted file is decrypted with
       @racket[passphrase] when the server is ready to take the key. For
       the key of a security key, @racket[on-touch] is called when the
       user is to touch the device, and @racket[pin] is called with the
       device's name when the device wants its PIN.}

 @item{@racket[interactive]: a procedure that answers the server's
       questions, as in @racket[interactive-credential].}

 @item{@racket[password]: a string, or a procedure that gets the number
       of the attempt, from 1, and returns @racket[#f] to give up.}

]

With @racket[through], the connection to @racket[host] is made by the
server at the other end of that client.

The @racket[timeout] in seconds is for the TCP connection; the limit for
logging in is in @racket[config], see @racket[make-session-config]. The
server's banner is passed to @racket[on-banner], and reasons why a
credential was not used are passed to @racket[on-note]. Neither is
printed; a banner can contain anything, including control characters.

Exceptions: @racket[exn:fail:network] when there is no connection,
@racket[exn:fail:ssh:host-key], @racket[exn:fail:ssh:auth], and
@racket[exn:fail:ssh:closed].}

@defproc[(ssh-client? [v any/c]) boolean?]{Recognizes connected clients.}

@defproc[(ssh-client-close! [client ssh-client?]) void?]{Ends the
connection and everything that uses it.}

@deftogether[(
@defstruct*[key-credential ([signer any/c])]
@defstruct*[password-credential ([get (-> exact-positive-integer? (or/c #f string?))]
                                 [change (or/c #f (-> string? (or/c #f string?)))]
                                 [tries exact-positive-integer?])]
@defstruct*[interactive-credential ([respond (-> string? string? (listof (cons/c string? boolean?)) (or/c #f (listof string?)))]
                                    [tries exact-positive-integer?])]
@defstruct*[gss-credential ([mech any/c] [host string?])]
)]{

Ways to log in, for the @racket[#:credentials] argument of
@racket[ssh-connect]. The @racket[change] procedure is called with the
server's text when the password has to be changed. The
@racket[respond] procedure is called with a name, an instruction, and
the questions, each a pair of a text and whether the answer may be shown
while it is typed.}

@; ----------------------------------------

@section[#:tag "ssh-commands"]{Running Commands}

@defproc[(ssh-run [client ssh-client?]
                  [command (or/c string? bytes?)]
                  [#:input input (or/c string? bytes? input-port?) #""]
                  [#:env env (listof (cons/c string? string?)) '()]
                  [#:pty pty (or/c #f pty-spec?) #f]
                  [#:requests requests list? '()])
         (values (or/c exact-nonnegative-integer? exit-signal? #f) bytes? bytes?)]{

Runs @racket[command] with the user's shell on the server, waits for its
end, and returns its status, what it wrote to its standard output, and
what it wrote to its standard error. The status is as from
@racket[ssh-process-wait].

The server passes the whole @racket[command] to a shell, so quote parts
that come from elsewhere. Servers accept few of the variables in
@racket[env], and do not say which.}

@defproc[(ssh-shell [client ssh-client?]
                    [command (or/c #f string? bytes?) #f]
                    [#:in in input-port? (current-input-port)]
                    [#:out out output-port? (current-output-port)]
                    [#:err err output-port? (current-error-port)]
                    [#:env env (listof (cons/c string? string?)) '()]
                    [#:requests requests list? '()])
         (or/c exact-nonnegative-integer? exit-signal? #f)]{

An interactive session: the login shell, or @racket[command]. When
@racket[in] is a terminal (on Linux and Mac OS), the session gets a
terminal of the same size and modes, and the local one is in raw mode
until the session ends, also when it ends by an exception or a break.}

@defproc[(ssh-client-run [client ssh-client?]
                         [what (or/c 'shell (list/c 'exec (or/c string? bytes?)) (list/c 'subsystem string?))]
                         [#:env env (listof (cons/c string? string?)) '()]
                         [#:pty pty (or/c #f pty-spec?) #f]
                         [#:requests requests list? '()])
         ssh-process?]{

Starts a program on the server without waiting for it.}

@deftogether[(
@defproc[(ssh-process? [v any/c]) boolean?]
@defproc[(ssh-process-in [p ssh-process?]) output-port?]
@defproc[(ssh-process-out [p ssh-process?]) input-port?]
@defproc[(ssh-process-err [p ssh-process?]) input-port?]
)]{

The program's standard ports. Close @racket[(ssh-process-in p)] to let
the program see the end of its input. A program that writes more than
the window of @racket[make-session-config] waits until its output is
read; the same holds for its standard error.}

@deftogether[(
@defproc[(ssh-process-wait [p ssh-process?]) (or/c exact-nonnegative-integer? exit-signal? #f)]
@defproc[(ssh-process-done-evt [p ssh-process?]) evt?]
)]{

Waits for the end of the program. The result is its exit status, an
@racket[exit-signal], or @racket[#f] if the server gave none. When the
connection ends first, the exception @racket[exn:fail:ssh:closed] is
raised. @racket[ssh-process-done-evt] returns an event that is ready
when @racket[ssh-process-wait] would not wait.}

@defstruct*[exit-signal ([name string?] [core? boolean?] [message string?]) #:transparent]{

A signal that ended the program. The name is without @litchar{SIG}.}

@deftogether[(
@defproc[(ssh-process-signal! [p ssh-process?] [name string?]) void?]
@defproc[(ssh-process-resize! [p ssh-process?] [pty pty-spec?]) void?]
)]{

Sends a signal, such as @racket["TERM"], or a new size of the terminal.
The protocol has no answer to these.}

@deftogether[(
@defstruct*[pty-spec ([term string?] [columns exact-nonnegative-integer?] [rows exact-nonnegative-integer?]
                      [width exact-nonnegative-integer?] [height exact-nonnegative-integer?]
                      [modes hash?]) #:transparent]
@defproc[(make-pty-spec [#:term term string? "xterm-256color"]
                        [#:columns columns exact-nonnegative-integer? 80]
                        [#:rows rows exact-nonnegative-integer? 24]
                        [#:width width exact-nonnegative-integer? 0]
                        [#:height height exact-nonnegative-integer? 0]
                        [#:modes modes hash? (hasheq)])
         pty-spec?]
)]{

A terminal to ask the server for. The width and height are in pixels, 0
when not known.}

@; ----------------------------------------

@section[#:tag "ssh-forwarding"]{Forwarding}

An @deftech{SSH address} is a pair of a host name and a port number, or a
string or path that names a Unix socket.

@deftogether[(
@defproc[(ssh-forward-local [client ssh-client?] [local any/c] [remote any/c] [#:log log (-> string? any) void]
                            [#:linger linger (>=/c 0) 10]) ssh-listener?]
@defproc[(ssh-forward-remote [client ssh-client?] [remote any/c] [local any/c] [#:log log (-> string? any) void]
                             [#:linger linger (>=/c 0) 10]) ssh-listener?]
)]{

Passes connections on, in the background, until the listener is closed.
@racket[ssh-forward-local] listens at @racket[local] on this machine, and
the server connects to @racket[remote]. @racket[ssh-forward-remote] has
the server listen at @racket[remote], and connects to @racket[local] from
here. Both are @tech{SSH addresses}; port 0 takes any free port, which
is then in @racket[ssh-listener-address].
The listener belongs to the current custodian: when that is shut down, the
listener is closed and the connections that were passed on end, while the
client stays usable.

When one side of a connection is closed altogether, what it has sent still
goes to the other side. It is given up, and @racket[log] is called, when the
other side takes nothing for @racket[linger] seconds.

@racketblock[
(define l (ssh-forward-local c '("127.0.0.1" . 8080) '("db.internal" . 80)))
(code:comment "... use port 8080 ...")
((ssh-listener-close l))
]}

@deftogether[(
@defproc[(ssh-client-connect-to [client ssh-client?] [address any/c]
                                [#:origin origin (cons/c string? exact-nonnegative-integer?) '("127.0.0.1" . 0)]) ssh-stream?]
@defproc[(ssh-client-listen [client ssh-client?] [address any/c]) ssh-listener?]
)]{

A connection that the server makes to @racket[address], and connections
that the server takes at @racket[address], for use in this program.
@racket[origin] is where the connection comes from, as told to the server.
The listener belongs to the current custodian, and ends when that is shut
down, when it is closed, or when the client's connection ends. Connections
that came before the client's connection ended can still be accepted after
that, with the data that they had received; then @racket[ssh-listener-accept-evt]
raises an exception. An address has one listener at a time: while there is
one, @racket[ssh-client-listen] raises an exception, but when that one is just
ending, it waits for the end.}

@deftogether[(
@defstruct*[ssh-stream ([in input-port?] [out output-port?] [close (-> any)] [abandon (-> any)] [peer any/c])]
@defstruct*[ssh-listener ([accept-evt evt?] [close (-> any)] [address any/c] [closed-evt evt?])]
)]{

Connections and listeners of any kind. @racket[close] sends what is
buffered first; @racket[abandon] drops it and does not wait. The result
of @racket[accept-evt] is an @racket[ssh-stream]; it raises an exception
when a connection could not be taken, and the listener goes on.
@racket[closed-evt] is ready once the listener is closed.}

@deftogether[(
@defproc[(ssh-forward-agent! [client ssh-client?] [path path-string? (code:line @#,elem{@envvar{SSH_AUTH_SOCK}})]) any/c]
@defproc[(ssh-forward-x11! [client ssh-client?]
                           [#:display display string? (code:line @#,elem{@envvar{DISPLAY}})]
                           [#:xauthority xauthority path-string? (code:line @#,elem{@envvar{XAUTHORITY}})])
         any/c]
)]{

Let programs on the server use the local agent or X display. The result
is to be given to the session that offers it to its programs:

@racketblock[
(ssh-shell c #:requests (list (ssh-forward-agent! c)))
]

Whoever controls the server can then use the keys in the agent as long
as the connection lasts, or do what any X client can, such as reading
the keyboard. The server never gets the display's real cookie.}

@; ----------------------------------------

@section[#:tag "ssh-sftp"]{Files}

The SFTP client speaks version 3 of the protocol, which is what OpenSSH
speaks. Paths are strings or byte strings; relative ones start from the
directory that the server chooses, normally the user's home directory.
Operations of several threads run at the same time.

@defproc[(ssh-open-sftp [client ssh-client?]) sftp?]{Starts an SFTP session.}

@deftogether[(
@defproc[(sftp? [v any/c]) boolean?]
@defproc[(sftp-close! [s sftp?]) void?]
@defproc[(sftp-extensions [s sftp?]) hash?]
)]{Recognizes a session, ends it, and returns the extensions that the
server announced, as a hash from names to byte strings.}

@deftogether[(
@defproc[(sftp-download [s sftp?] [path (or/c string? bytes?)] [out output-port?]
                        [#:requests requests exact-positive-integer? 64]
                        [#:progress progress (-> exact-nonnegative-integer? any) void]) any]
@defproc[(sftp-upload [s sftp?] [in input-port?] [path (or/c string? bytes?)] [attributes attrs? no-attrs]
                      [#:requests requests exact-positive-integer? 64]
                      [#:progress progress (-> exact-nonnegative-integer? any) void]
                      [#:exclusive? exclusive? any/c #f]) any]
@defproc[(sftp-get-bytes [s sftp?] [path (or/c string? bytes?)]) bytes?]
@defproc[(sftp-put-bytes [s sftp?] [content bytes?] [path (or/c string? bytes?)] [attributes attrs? no-attrs]) any]
)]{

Copy whole files, with up to @racket[requests] requests under way at a
time. @racket[progress] is called with the number of bytes copied so far.
An upload replaces an existing file, unless @racket[exclusive?] is true;
then it fails if there is one.}

@deftogether[(
@defproc[(sftp-list [s sftp?] [path (or/c string? bytes?)]) (listof (cons/c bytes? attrs?))]
@defproc[(sftp-stat [s sftp?] [path (or/c string? bytes?)]) attrs?]
@defproc[(sftp-lstat [s sftp?] [path (or/c string? bytes?)]) attrs?]
@defproc[(sftp-set-stat! [s sftp?] [path (or/c string? bytes?)] [attributes attrs?]) any]
@defproc[(sftp-realpath [s sftp?] [path (or/c string? bytes?)]) bytes?]
@defproc[(sftp-readlink [s sftp?] [path (or/c string? bytes?)]) bytes?]
@defproc[(sftp-statvfs [s sftp?] [path (or/c string? bytes?)]) hash?]
@defproc[(sftp-make-directory [s sftp?] [path (or/c string? bytes?)] [attributes attrs? no-attrs]) any]
@defproc[(sftp-remove-directory [s sftp?] [path (or/c string? bytes?)]) any]
@defproc[(sftp-delete [s sftp?] [path (or/c string? bytes?)]) any]
@defproc[(sftp-rename [s sftp?] [from (or/c string? bytes?)] [to (or/c string? bytes?)] [#:replace? replace? any/c #f]) any]
@defproc[(sftp-make-link [s sftp?] [target (or/c string? bytes?)] [path (or/c string? bytes?)]) any]
)]{

Work on directories and names. @racket[sftp-list] leaves out
@litchar{.} and @litchar{..}. The names in it come from the server and
can contain anything, so check them before using one as a local path.
@racket[sftp-stat] follows links and @racket[sftp-lstat] does not.
@racket[sftp-rename] fails when there is a file at @racket[to], unless
@racket[replace?] is true, which needs a server with OpenSSH's extension.
@racket[sftp-make-link] makes a symbolic link at @racket[path].
@racket[sftp-statvfs] returns a hash with the sizes of the file system,
such as @racket['block-size] and @racket['available].}

@deftogether[(
@defproc[(sftp-open [s sftp?] [path (or/c string? bytes?)]
                    [mode (listof (or/c 'read 'write 'append 'create 'truncate 'exclusive))]
                    [attributes attrs? no-attrs]) sftp-file?]
@defproc[(sftp-file? [v any/c]) boolean?]
@defproc[(sftp-read [f sftp-file?] [offset exact-nonnegative-integer?] [amount exact-positive-integer?]) (or/c bytes? eof-object?)]
@defproc[(sftp-write [f sftp-file?] [offset exact-nonnegative-integer?] [content bytes?]) any]
@defproc[(sftp-file-stat [f sftp-file?]) attrs?]
@defproc[(sftp-file-sync! [f sftp-file?]) any]
@defproc[(sftp-file-close! [f sftp-file?]) any]
)]{

Work on parts of files. @racket[sftp-read] may return fewer bytes than
asked for. @racket[sftp-file-sync!] waits until the server has written
the file to its disk, and needs a server with OpenSSH's extension.}

@deftogether[(
@defstruct*[attrs ([size (or/c #f exact-nonnegative-integer?)]
                   [uid (or/c #f exact-nonnegative-integer?)] [gid (or/c #f exact-nonnegative-integer?)]
                   [permissions (or/c #f exact-nonnegative-integer?)]
                   [atime (or/c #f exact-nonnegative-integer?)] [mtime (or/c #f exact-nonnegative-integer?)])
             #:transparent]
@defthing[no-attrs attrs?]
@defproc[(attrs-type [a attrs?]) (or/c #f 'file 'directory 'link 'other)]
)]{

What is known about a file; @racket[#f] is for what the server did not
say, or what is not to be changed. The permissions include the type of
the file, which @racket[attrs-type] extracts.}

@defstruct*[(exn:fail:sftp exn:fail) ([code exact-nonnegative-integer?])]{

Raised when the server refuses an operation. Code 2 stands for a file
that does not exist, 3 for missing permission.}

@; ----------------------------------------

@section[#:tag "ssh-keys"]{Keys}

@defproc[(ssh-generate-key [path path-string?]
                           [#:type type (or/c 'ed25519 'p256 'p384 'p521
                                         'mldsa44-ed25519 'mldsa87-p384)
                                   'ed25519]
                           [#:passphrase passphrase (or/c #f string? bytes?) #f]
                           [#:comment comment string? ""])
         any/c]{

Makes a key pair and writes it to @racket[path], readable only for the
user, and @italic{path}@filepath{.pub}, in OpenSSH's formats. Existing
files are not replaced. The result is the public key.

The types @racket['mldsa44-ed25519] and @racket['mldsa87-p384] make
@deftech{hybrid keys}, whose signatures are to withstand attacks with a
quantum computer: each signature consists of one with ML-DSA and one with
an elliptic curve, and it is valid only if both are. Their names in the
protocol are @tt{ssh-mldsa44-ed25519}, which OpenSSH knows since version
10.6, and @tt{ssh-mldsa87-p384}, which is not in a release of OpenSSH
yet. A server or client that does not know the type of a key cannot use
it, so keep a key of another type for older ones. A server can have host
keys of several types; when no key of the server is known yet,
@racket[ssh-connect] prefers certificates to plain keys, and among each
of them the hybrid ones. Certificates that are signed with a hybrid key
are refused by OpenSSH before version 10.6p2 unless its option
@tt{CASignatureAlgorithms} allows them. A client of OpenSSH 10.6p2 that
knows only a server's older key reports a changed host key when the
server also has a certificate for a hybrid key. These keys are not compatible with those of type
@tt{ssh-mldsa44-ed25519@"@"openssh.com} that OpenSSH 10.4 and 10.5 can
make.}

@defproc[(ssh-fingerprint [public any/c]) string?]{The SHA-256
fingerprint, in the form that @exec{ssh-keygen -l} shows.}

@defproc[(read-public-key-file [path path-string?]) any/c]{Reads a
@filepath{.pub} file.}

@subsection[#:tag "ssh-security-keys"]{Security Keys}

The private half of such a key is in a FIDO2 device, which signs when the
user touches it. The devices are found on USB, on Linux and Mac OS;
devices that speak only the older U2F protocol are not supported.

@deftogether[(
@defproc[(security-key-devices) list?]
@defproc[(fido-device-name [device any/c]) string?]
)]{The devices that are plugged in, and the name of one.}

@defproc[(ssh-generate-security-key [path path-string?] [device any/c]
                                    [#:type type (or/c 'ed25519 'p256 'p384) 'ed25519]
                                    [#:passphrase passphrase (or/c #f string? bytes?) #f]
                                    [#:comment comment string? ""]
                                    [#:application application string? "ssh:"]
                                    [#:user user string? "ssh"]
                                    [#:resident? resident? any/c #f]
                                    [#:touch? touch? any/c #t]
                                    [#:verify? verify? any/c #f]
                                    [#:pin pin (-> string? (or/c #f string?)) (lambda (device) #f)]
                                    [#:on-touch on-touch (-> any) void])
         any/c]{

Like @racket[ssh-generate-key], with the private half in
@racket[device]; the file is of no use without it. With
@racket[verify?], each signature needs the device's PIN. Most devices then
do not say that they have the key before they get the PIN. If several
devices with a PIN are plugged in, the user is first to touch the right one,
so that the PIN goes to no other. If there is only one, it gets the PIN, and a
wrong PIN uses up one of its attempts even when the key is in a device that
is not plugged in. With
@racket[resident?], the device keeps the key's handle under
@racket[application], which must start with @litchar{ssh:}, and
@racket[user], and the file can be made again with
@racket[ssh-resident-keys]. Without @racket[touch?], the key signs
without a touch, which servers refuse unless told otherwise. Few devices
make a @racket['p384] key; one that does not refuses with
@racket['unsupported-algorithm].

With @racket[verify?] or @racket[resident?], a device that has no way to
protect such keys (credProtect, a part of CTAP 2.1) is refused before
anything is made, with @racket['unsupported]: it would sign without the PIN
for whoever changes the file, or list the keys it keeps for whoever has
it.}

@defproc[(ssh-resident-keys [device any/c]
                            [path-for (-> any/c bytes? (or/c #f path-string?))]
                            [#:pin pin (-> string? (or/c #f string?))]
                            [#:passphrase passphrase (or/c #f string? bytes?) #f])
         list?]{

Writes files for the keys that the device keeps. @racket[path-for] is
called with a public key and its application, and returns where to write
it, or @racket[#f] to leave it out. The result is the list of public keys
that were written.}

@defstruct*[(exn:fail:fido exn:fail) ([code any/c] [retries (or/c #f exact-nonnegative-integer?)])]{

Raised when a device cannot do what is asked. @racket[retries] is the
number of PIN attempts left after a wrong one; a device locks itself
after too many.}

@subsection[#:tag "ssh-kerberos"]{Kerberos}

With @racket[#:kerberos] in @racket[ssh-connect], the client uses the
tickets in the file named by @envvar{KRB5CCNAME}, or in
@filepath{/tmp/krb5cc_}@italic{uid}. Caches of other kinds cannot be
read; that includes the default one of Mac OS, for which
@exec{kinit -c FILE:}@italic{path} makes a file. When there is no ticket
for the server yet, it is requested from the KDCs that
@filepath{krb5.conf} (or @envvar{KRB5_CONFIG}) lists for the realm, over
TCP; they are not looked up in the DNS.

The ticket is for the host name as given to @racket[ssh-connect], in
lower case. Use a string for @racket[#:kerberos] when the server's
principal has another name. Tickets are not forwarded. The encryption
types are the four with AES (@rfc[3962] and @rfc[8009]).

@; ----------------------------------------

@section[#:tag "ssh-server"]{Servers}

@defproc[(ssh-serve [#:port port (integer-in 0 65535) 22]
                    [#:host host (or/c #f string?) "127.0.0.1"]
                    [#:listener listener (or/c #f ssh-listener?) #f]
                    [#:host-keys host-keys (listof path-string?)]
                    [#:authorized-keys authorized-keys (or/c #f (-> string? (or/c #f path-string? list?))) #f]
                    [#:keytab keytab (or/c #f path-string?) #f]
                    [#:principal-allowed principal-allowed (or/c #f (-> string? string? any/c)) #f]
                    [#:password password (or/c #f (-> string? string? any/c)) #f]
                    [#:interactive interactive (or/c #f procedure?) #f]
                    [#:policy policy any/c #f]
                    [#:session session (or/c #f (-> ssh-session? any/c)) #f]
                    [#:shell shell (or/c #f path-string?) #f]
                    [#:environment environment (or/c list? (-> ssh-session? list?)) (code:line @#,elem{see below})]
                    [#:sftp sftp (or/c #f (-> string? any/c (or/c #f sftp-fs?))) #f]
                    [#:accept-env accept-env (-> string? any/c) (code:line @#,elem{@envvar{LANG} and @envvar{LC_*}})]
                    [#:connect connect (or/c boolean? (-> string? any/c any/c (or/c #f ssh-stream?))) #f]
                    [#:listen listen (or/c boolean? (-> string? any/c any/c (or/c #f ssh-listener?))) #f]
                    [#:agent? agent? any/c #f]
                    [#:x11? x11? any/c #f]
                    [#:transport-config transport-config any/c (make-transport-config)]
                    [#:config config any/c (make-session-config)]
                    [#:max-connections max-connections exact-positive-integer? 1000]
                    [#:max-unauthenticated max-unauthenticated exact-positive-integer? 50]
                    [#:max-sftp-handles max-sftp-handles exact-positive-integer? 256]
                    [#:max-connection-sftp-handles max-connection-sftp-handles exact-positive-integer? 512]
                    [#:terminal-linger terminal-linger (>=/c 0) 0.2]
                    [#:on-note on-note (-> string? any) void]
                    [#:on-error on-error (-> any/c any) void])
         ssh-server?]{

Starts a server and returns. It offers nothing that is not asked for: at
least one way to log in must be given, and sessions, files, and
forwarding are off by default. A host key that this library cannot use,
such as an RSA key that is too large, is an error.

@bold{All of the server runs as the user of this process.} The name that
a client logs in with is only passed on to the procedures below; there is
no switch to another account, and no separation of privileges. It is no
replacement for the system's @exec{sshd} on a machine with several users.

@bold{Logging in.}

@itemlist[

 @item{@racket[authorized-keys] is called with the user's name and
       returns the path of a file in the format of OpenSSH's
       @filepath{authorized_keys}, or @racket[#f]. The options in it are
       honored (@tt{command}, @tt{restrict}, @tt{from},
       @tt{permitopen}, @tt{cert-authority}, and so on); a line with an
       option that is not known is not used.}

 @item{@racket[keytab] lets clients in with Kerberos tickets for a
       @tt{host} principal in that file. @racket[principal-allowed] is
       called with the user's name and the client's principal, which must
       be in UTF-8. Without
       it, @italic{user}@litchar["@"]@italic{REALM} can log in as
       @italic{user}, for the default realm in @filepath{krb5.conf}.}

 @item{@racket[password] is called with the user's name and the password.
       It should take the same time for an unknown user as for a wrong
       password.}

]

A procedure that returns @racket[#f] refuses. Another value lets the user
in, and is then in @racket[ssh-session-info].

@bold{Sessions.} With @racket[session], the procedure is called for each
session, in a thread of its own, and returns the exit status:

@racketblock[
(ssh-serve #:port 2222 #:host-keys '("host_ed25519")
           #:authorized-keys (lambda (user) "authorized_keys")
           #:session (lambda (s)
                       (fprintf (ssh-session-out s) "hello ~a\n" (ssh-session-user s))
                       0))
]

With @racket[shell], commands and interactive sessions run under that
shell instead, on Linux and Mac OS with a terminal when the client wants
one. Their environment is @racket[environment], a list of pairs of names
and values, by default a few variables of this process such as
@envvar{HOME} and @envvar{PATH}, together with those of the client that
@racket[accept-env] allows. @racket[agent?] and @racket[x11?] allow
clients to forward their agent and X display to these programs.
A session with a terminal ends with its program, once the output that is
still in the terminal has been passed on. When programs in the background
keep the terminal, it ends after @racket[terminal-linger] seconds in which
no output came from them. Mac OS drops output that nobody has taken from the
terminal about half a second after the program's end, so a client that does
not read for so long can miss the last of it.

With @racket[sftp], the procedure is called for each SFTP session with
the user's name and the session's info, and returns the files to serve.
A session can have @racket[max-sftp-handles] files and directories open at
once, and all sessions of a connection together
@racket[max-connection-sftp-handles]; opening another one fails. Each open
file of @racket[make-local-fs] takes a file descriptor of this process, so
the two limits, times the number of connections, should suit what the
system allows it.

@bold{Forwarding.} @racket[connect] is called with the user's name, the
info, and the @tech{SSH address} that the client wants to connect to, and
@racket[listen] with one that the client wants the server to listen at.
@racket[#t] allows any, as far as the key's options do.

By default the server listens only for connections from the same machine;
use @racket[#f] as @racket[host] for all. The exceptions of connections
that end with an error are passed to @racket[on-error].}

@deftogether[(
@defproc[(ssh-server? [v any/c]) boolean?]
@defproc[(ssh-server-stop! [server ssh-server?] [#:close-connections? close-connections? any/c #t]) any]
@defproc[(ssh-server-address [server ssh-server?]) any/c]
@defproc[(ssh-server-connections [server ssh-server?]) any/c]
)]{Operations on a running server. The address has the port that was
taken when @racket[#:port] was 0. After @racket[ssh-server-stop!] the
server takes no new connections; those that are open are closed, unless
@racket[close-connections?] is @racket[#f].}

@deftogether[(
@defproc[(ssh-session? [v any/c]) boolean?]
@defproc[(ssh-session-user [s ssh-session?]) string?]
@defproc[(ssh-session-info [s ssh-session?]) any/c]
@defproc[(ssh-session-peer [s ssh-session?]) any/c]
@defproc[(ssh-session-command [s ssh-session?]) (or/c 'shell (list/c 'exec bytes?) (list/c 'subsystem string?))]
@defproc[(ssh-session-env [s ssh-session?]) list?]
@defproc[(ssh-session-pty [s ssh-session?]) (or/c #f pty-spec?)]
@defproc[(ssh-session-in [s ssh-session?]) input-port?]
@defproc[(ssh-session-out [s ssh-session?]) output-port?]
@defproc[(ssh-session-err [s ssh-session?]) output-port?]
@defproc[(ssh-session-closed-evt [s ssh-session?]) evt?]
@defproc[(set-ssh-session-on-signal! [s ssh-session?] [proc (or/c #f (-> string? any))]) void?]
@defproc[(set-ssh-session-on-resize! [s ssh-session?] [proc (or/c #f (-> pty-spec? any))]) void?]
)]{

What a session procedure works with. A client that uses a terminal sends
the keys as they are typed and expects the server to echo them; the
library does not do that.

@racket[ssh-session-closed-evt] is ready when the client has closed the
session or is gone. The session procedure should then return: until it
does, it counts as one of the client's channels.

When keys can have options in an @filepath{authorized_keys} file, a
session procedure should honor a forced command, which is in the info:
see @racket[authorization]. @racket[#:shell] and @racket[#:sftp] do so by
themselves.}

@defstruct*[exit-status-signal ([name string?] [core? boolean?] [message string?]) #:transparent]{

A result of a session procedure that tells the client that a signal ended
the program.}

@defstruct*[authorization ([entry any/c] [command (or/c #f bytes?)]
                           [pty? boolean?] [agent? boolean?] [x11? boolean?] [forward? boolean?]
                           [permit-open (or/c #f list?)] [permit-listen (or/c #f list?)]
                           [environment list?] [touch? boolean?] [verified? boolean?]) #:transparent]{

The session's info after a login with @racket[#:authorized-keys]: what
the key's options allow. @racket[command] is the command to run in place
of the client's.}

@defproc[(make-local-fs [#:root root path-string? "/"]
                        [#:directory directory path-string? (code:line @#,elem{see below})]
                        [#:read-only? read-only? any/c #f])
         sftp-fs?]{

The files under @racket[root], for @racket[#:sftp], on Linux and Mac OS.
Clients see @racket[root] as @filepath{/}, and symbolic links are
followed as if it were. The session starts in @racket[directory], as the
client sees it: by default the current directory when @racket[root] is
@filepath{/}, and otherwise @filepath{/}. Only regular files can be
opened.

The check that a path stays under @racket[root] is safe against clients,
also with several sessions. For that, all file systems of a @tech[#:doc '(lib "scribblings/reference/reference.scrbl")]{place}
take turns with operations on names. It is not safe against other programs or places that change
the directories under @racket[root] at the same time.}

@defstruct*[sftp-fs ([open (-> bytes? (listof symbol?) attrs? sftp-fs-file?)]
                     [stat (-> bytes? boolean? attrs?)]
                     [set-stat (-> bytes? attrs? any)]
                     [list (-> bytes? (listof bytes?))]
                     [make-directory (-> bytes? attrs? any)]
                     [remove-directory (-> bytes? any)]
                     [delete (-> bytes? any)]
                     [rename (-> bytes? bytes? boolean? any)]
                     [make-link (-> bytes? bytes? any)]
                     [read-link (-> bytes? bytes?)]
                     [real-path (-> bytes? bytes?)]
                     [statvfs (or/c #f (-> bytes? list?))])]{

Files that a server offers, for @racket[#:sftp]; they need not be on a
disk. The procedures do what the client's operations of similar names do,
and raise @racket[exn:fail:sftp] to refuse. The second argument of
@racket[stat] tells whether to follow a link, the third of
@racket[rename] whether to replace a file, and the first of
@racket[make-link] is what the link refers to. The procedures of one
session are called one after the other.}

@defstruct*[sftp-fs-file ([read (-> exact-nonnegative-integer? exact-positive-integer? (or/c bytes? eof-object?))]
                          [write (-> exact-nonnegative-integer? bytes? any)]
                          [stat (-> attrs?)]
                          [set-stat (-> attrs? any)]
                          [sync (or/c #f (-> any))]
                          [close (-> any)])]{

An open file of an @racket[sftp-fs]; the numbers are offsets and amounts
in bytes.}

@; ----------------------------------------

@section[#:tag "ssh-config"]{Configuration and Errors}

@defproc[(make-session-config [#:login-timeout login-timeout (or/c #f (>/c 0)) 120]
                              [#:keepalive keepalive (or/c #f (>/c 0)) #f]
                              [#:keepalive-count keepalive-count exact-positive-integer? 3]
                              [#:window window (integer-in 32768 2147483647) 2097152]
                              [#:max-channels max-channels exact-positive-integer? 1000]
                              [#:max-forwarded max-forwarded exact-positive-integer? 1000]
                              [#:max-listeners max-listeners exact-positive-integer? 100]
                              [#:max-requests max-requests exact-positive-integer? 1000]
                              [#:max-request-bytes max-request-bytes exact-positive-integer? 1048576]
                              [#:request-timeout request-timeout (or/c #f (>/c 0)) 60]
                              [#:output-buffer output-buffer exact-positive-integer? 262144]
                              [#:output-limit output-limit exact-positive-integer? 1048576]
                              [#:linger linger (>=/c 0) 5])
         any/c]{

Limits of one connection, for clients and servers. Times are in seconds.

After @racket[keepalive] seconds without any data, the peer is asked for
a sign of life, and after @racket[keepalive-count] questions without an
answer the connection counts as lost. By default nothing is asked, so a
connection to a machine that is gone can stay open for ever.
@racket[window] is how much a peer can send on a channel before the
program has read it; it also limits the speed over long distances.

@racket[max-channels] limits how many channels the peer can have open at
once. What the
peer has started with a channel, such as a command or a connection to a
target, counts until it has ended, even when the channel is closed.
When a client closes the session of a terminal, its program is hung up;
a command without a terminal goes on until it ends by itself or the
connection does.

@racket[max-forwarded] limits the connections that this side's listeners
have accepted and forward to the peer, such as those of
@racket[ssh-forward-local] in a client and of
@racket[ssh-forward-remote] in the server, all of them together. The next
one waits until another has ended. They do not count for the peer's
@racket[max-channels]. @racket[max-listeners] is how many listeners a client
can have in the server.

@racket[max-requests] and @racket[max-request-bytes] limit what the peer has
asked for while the program's procedures, such as those of
@racket[set-ssh-session-on-signal!] and @racket[#:on-note], have not
returned from what came before. At either limit nothing more that the peer
sends is looked at, on any channel, until some of it is done. A procedure
that itself waits for something from the peer can then block the connection,
so it should do that in a thread of its own.

A connection that is blocked in this way may soon stop reading, and then
it cannot notice that the peer is gone. So it ends when it has not read for
@racket[request-timeout] seconds and none of these procedures has returned in
that time. With @racket[#f] it waits for as long as they take.
@racket[keepalive] does not count this time.

@racket[linger] is how many seconds the last output may take when the
connection is closed. In a server it is also the time after which forwarded
data is given up, as with @racket[ssh-forward-local].}

@defproc[(make-transport-config [#:software software string? "Racket_net_ssh"]
                                [#:kex kex (listof string?) (code:line @#,elem{all})]
                                [#:host-keys host-keys (listof string?) (code:line @#,elem{all})]
                                [#:ciphers ciphers (listof string?) (code:line @#,elem{all})]
                                [#:macs macs (listof string?) (code:line @#,elem{all})]
                                [#:compression compression (listof string?) '("none")]
                                [#:max-packet max-packet exact-positive-integer? 262144]
                                [#:banner-limit banner-limit exact-positive-integer? 65536]
                                [#:max-inflated max-inflated exact-positive-integer? 262144]
                                [#:min-rsa-bits min-rsa-bits exact-positive-integer? 2048]
                                [#:gex-bits gex-bits (list/c exact-positive-integer? exact-positive-integer? exact-positive-integer?) '(2048 3072 8192)]
                                [#:rekey-bytes rekey-bytes exact-positive-integer? (expt 2 30)]
                                [#:rekey-packets rekey-packets exact-positive-integer? (expt 2 31)]
                                [#:rekey-seconds rekey-seconds (or/c #f (>/c 0)) 3600])
         any/c]{

The algorithms, by their names in the protocol and in the order of
preference, and when to exchange new keys. Compression is off by default;
@racket['("zlib@openssh.com" "none")] turns it on, after login, with peers
that have it.

@racket[gex-bits] is @racket[(list min preferred max)] for
@racket["diffie-hellman-group-exchange-sha256"], whose group is not fixed by
its name. A client asks the server for a prime of @racket[preferred] bits and
refuses one outside @racket[min] and @racket[max]; a server serves the
smallest group it has that reaches what the client preferred, within both
sides' bounds, and the exchange fails when no size satisfies both. The size
that was settled on is @racket[algorithms-group-bits]. Whether the prime is
one is the server's word: the signature over the exchange hash covers it, so
a server that lies there is a server the client has already authenticated.}

@deftogether[(
@defproc[(ssh-client-details [client ssh-client?]) ssh-details?]
@defproc[(ssh-session-details [session ssh-session?]) ssh-details?]
@defproc[(ssh-connection-details [connection ssh-connection?]) ssh-details?]
@defstruct*[ssh-details ([peer @#,elem{SSH address}]
                         [own-version bytes?] [peer-version (or/c #f bytes?)]
                         [own-offer (or/c #f msg:kexinit?)] [peer-offer (or/c #f msg:kexinit?)]
                         [algorithms (or/c #f algorithms?)]
                         [host-key (or/c #f ssh-public?)] [host-key-algorithm (or/c #f string?)]
                         [session-id (or/c #f bytes?)] [extensions (hash/c string? bytes?)]
                         [strict? boolean?] [config any/c]
                         [user (or/c #f string?)] [method (or/c #f string?)] [auth-info any/c]
                         [signature (or/c #f signature-info?)]
                         [notes (listof string?)] [traffic ssh-traffic?])]
@defstruct*[ssh-traffic ([sent-bytes exact-nonnegative-integer?] [sent-packets exact-nonnegative-integer?]
                         [sent-keyed-at real?]
                         [received-bytes exact-nonnegative-integer?] [received-packets exact-nonnegative-integer?]
                         [received-keyed-at real?] [at real?])]
@defproc[(algorithms? [v any/c]) boolean?]
@defproc[(algorithms-kex [a algorithms?]) string?]
@defproc[(algorithms-host-key [a algorithms?]) string?]
@defproc[(algorithms-cipher-c2s [a algorithms?]) string?]
@defproc[(algorithms-cipher-s2c [a algorithms?]) string?]
@defproc[(algorithms-mac-c2s [a algorithms?]) (or/c #f string?)]
@defproc[(algorithms-mac-s2c [a algorithms?]) (or/c #f string?)]
@defproc[(algorithms-compression-c2s [a algorithms?]) string?]
@defproc[(algorithms-compression-s2c [a algorithms?]) string?]
@defproc[(algorithms-group-bits [a algorithms?]) (or/c #f exact-positive-integer?)]
)]{

What a connection is made of, as the protocol itself states it, so that a
program can judge the connection and decide for itself what to do with it.
Nothing here is advice, and nothing is held back as too detailed.

@racket[algorithms-group-bits] is the size of the prime that
@racket["diffie-hellman-group-exchange-sha256"] settled on, since that
exchange's name does not say which group it ran over; for every other
exchange it is @racket[#f].

@racket[algorithms] is what was agreed, each direction on its own, and
@racket[mac-c2s] or @racket[mac-s2c] is @racket[#f] where the cipher
authenticates by itself. @racket[own-offer] and @racket[peer-offer] are the
@tt{SSH_MSG_KEXINIT} messages that produced it, so a caller can also see
what the other end offered but did not get. Both are @racket[#f] until the
first key exchange, and they are replaced at every later one, at the moment
@racket[algorithms] is, so the three always describe one exchange. Keeping
them costs the two messages themselves for as long as the connection lasts,
which @racket[transport-config-max-packet] bounds.

@racket[host-key] is the key the server identified itself with, as read by
@racket[read-public-key-file], or @racket[#f] on the server's own side;
@racket[host-key-algorithm] is the name it was agreed under, which for a
certificate differs from the key's own type. @racket[session-id] is the
exchange hash of the first key exchange, which the signatures of the session
are bound to. @racket[extensions] is what the peer sent in
@tt{SSH_MSG_EXT_INFO}. @racket[strict?] tells whether both sides agreed to
strict key exchange.

A connection from @racket[ssh-server-connections] can be younger than its
first packet: there @racket[peer-version] is @racket[#f] until the peer's
identification line arrives, as @racket[own-offer], @racket[peer-offer],
@racket[algorithms] and @racket[session-id] are until the exchange.

@racket[user] and @racket[method] are who logged in and by which method, as
the protocol names it, or @racket[#f] before that; @racket[auth-info] is
what the server's check of that method returned, and with more than one
method the list of @racket[(cons method info)] with the last one first.

@racket[signature] is what the public-key signature that let this user in
said, as @racket[verify-signature] reports it, or @racket[#f] where no public
key was used and on the client's own side. For a security key it carries the
flags and the counter the device sent; for a WebAuthn signature it also
carries the origin the browser signed for, its @tt{clientData} and the
authenticator's extension data, none of which this library judges. A server
that will take a key only from certain origins reads the same thing while the
login is still open, through the @racket[check] of a
@racket[make-key-permission], whose false answer refuses the key.

@racket[traffic] counts what the ciphers in force have carried, each way,
as the cipher counted it, and when each direction took those keys: a side
sends @tt{SSH_MSG_NEWKEYS} when it is ready and receives the peer's when the
peer is, so the two times differ and the two halves of the count can belong
to different exchanges. @racket[(- at received-keyed-at)] is how long the
receiving keys have been in use. Within one direction the two counts are
read together; a read while a packet is being sealed is that packet's bytes
behind. The limits that
decide the next exchange are in @racket[config], which is read with
@racket[transport-config?] and the accessors
@racket[transport-config-software], @racket[-kex], @racket[-host-keys],
@racket[-ciphers], @racket[-macs], @racket[-compression],
@racket[-max-packet], @racket[-banner-limit], @racket[-max-inflated],
@racket[-min-rsa-bits], @racket[-gex-bits], @racket[-rekey-bytes], @racket[-rekey-packets] and
@racket[-rekey-seconds]. A configuration is made by
@racket[make-transport-config], which checks the names; there is no other
constructor, and the same holds for @racket[algorithms]. Reading any of this
does not disturb the connection.

@racket[ssh-server-connections] gives the connections of a server, for
@racket[ssh-connection-details]. The version strings, the session id and the
host key's blob are copies that cannot be written to, because the transport
reads what they hold at every later key exchange.}

@deftogether[(
@defproc[(ssh-public? [v any/c]) boolean?]
@defproc[(ssh-public-type [p ssh-public?]) string?]
@defproc[(ssh-public-blob [p ssh-public?]) bytes?]
@defproc[(ssh-public-key [p ssh-public?]) any/c]
@defproc[(ssh-public-application [p ssh-public?]) (or/c #f string?)]
@defproc[(ssh-public-cert [p ssh-public?]) (or/c #f ssh-cert?)]
@defproc[(ssh-cert? [v any/c]) boolean?]
@defproc[(ssh-cert-serial [c ssh-cert?]) exact-nonnegative-integer?]
@defproc[(ssh-cert-kind [c ssh-cert?]) (or/c 'user 'host)]
@defproc[(ssh-cert-id [c ssh-cert?]) string?]
@defproc[(ssh-cert-principals [c ssh-cert?]) (listof string?)]
@defproc[(ssh-cert-after [c ssh-cert?]) exact-nonnegative-integer?]
@defproc[(ssh-cert-before [c ssh-cert?]) exact-nonnegative-integer?]
@defproc[(ssh-cert-critical [c ssh-cert?]) (hash/c string? bytes?)]
@defproc[(ssh-cert-extensions [c ssh-cert?]) (hash/c string? bytes?)]
@defproc[(ssh-cert-ca [c ssh-cert?]) ssh-public?]
@defproc[(ssh-cert-signed [c ssh-cert?]) bytes?]
@defproc[(ssh-cert-signature [c ssh-cert?]) bytes?]
)]{

A public key as the protocol sends it: @racket[type] is the algorithm name
it came under, @racket[blob] the bytes that were signed over,
@racket[key] the key itself for this library's cryptography, and
@racket[application] the origin a @tt{sk} key was made for. These are what
@racket[read-public-key-file] returns and what @racket[ssh-details-host-key]
holds.

@racket[cert] is the certificate, where the key came with one. Its validity
window is @racket[after] inclusive to @racket[before] exclusive, in seconds
since 1970; @racket[principals] are the names it is good for, empty for any;
@racket[critical] and @racket[extensions] are its two option tables;
@racket[ca] is the key that signed it and @racket[signature] that signature,
over @racket[signed].}

@deftogether[(
@defproc[(ssh-client-rekey! [client ssh-client?]) void?]
@defproc[(ssh-session-rekey! [session ssh-session?]) void?]
@defproc[(ssh-connection-rekey! [connection ssh-connection?]) void?]
@defproc[(ssh-connection-close! [connection ssh-connection?] [#:wait? wait? any/c #t]) void?]
)]{

Asks for a key exchange now, whatever the limits given to
@racket[make-transport-config] say, and returns before it is done; what
@racket[ssh-details-traffic] counts starts again when the new keys come into
use. A request before login, or on a connection that has ended, does
nothing. @racket[ssh-connection-close!] ends a connection of a server.}

@deftogether[(
@defproc[(msg:kexinit? [v any/c]) boolean?]
@defproc[(msg:kexinit-cookie [m msg:kexinit?]) bytes?]
@defproc[(msg:kexinit-kex [m msg:kexinit?]) (listof string?)]
@defproc[(msg:kexinit-host-key [m msg:kexinit?]) (listof string?)]
@defproc[(msg:kexinit-cipher-c2s [m msg:kexinit?]) (listof string?)]
@defproc[(msg:kexinit-cipher-s2c [m msg:kexinit?]) (listof string?)]
@defproc[(msg:kexinit-mac-c2s [m msg:kexinit?]) (listof string?)]
@defproc[(msg:kexinit-mac-s2c [m msg:kexinit?]) (listof string?)]
@defproc[(msg:kexinit-compression-c2s [m msg:kexinit?]) (listof string?)]
@defproc[(msg:kexinit-compression-s2c [m msg:kexinit?]) (listof string?)]
@defproc[(msg:kexinit-language-c2s [m msg:kexinit?]) (listof string?)]
@defproc[(msg:kexinit-language-s2c [m msg:kexinit?]) (listof string?)]
@defproc[(msg:kexinit-guess-follows? [m msg:kexinit?]) boolean?]
@defproc[(msg:kexinit-reserved [m msg:kexinit?]) exact-nonnegative-integer?]
)]{

An @tt{SSH_MSG_KEXINIT} message: what one side offered. Each list is in
that side's order of preference, and a name it sent that this library does
not implement is in the list all the same. The two @tt{mac} lists also
cover the ciphers that authenticate by themselves, which ignore them.}

@deftogether[(
@defstruct*[(exn:fail:ssh exn:fail) ([code any/c])]
@defstruct*[(exn:fail:ssh:closed exn:fail) ([code (or/c #f exact-integer?)] [by-peer? boolean?])]
@defstruct*[(exn:fail:ssh:auth exn:fail) ([methods (listof string?)] [notes (listof string?)])]
@defstruct*[(exn:fail:ssh:open exn:fail) ([code (or/c #f exact-integer?)])]
@defstruct*[(exn:fail:ssh:passphrase exn:fail) ([missing? boolean?])]
@defstruct*[(exn:fail:ssh:host-key exn:fail) ([reason symbol?] [public any/c] [fingerprint string?])]
)]{

@itemlist[

 @item{@racket[exn:fail:ssh]: the peer broke the protocol, or a file does
       not have the expected format.}

 @item{@racket[exn:fail:ssh:closed]: the connection has ended. Reading
       from a port of the connection raises it after the data that
       arrived, instead of returning @racket[eof].}

 @item{@racket[exn:fail:ssh:auth]: the server took no credential.
       @racket[methods] is what it would still take, and @racket[notes]
       has reasons why some were not tried.}

 @item{@racket[exn:fail:ssh:open]: the peer refused a session or a
       forwarding.}

 @item{@racket[exn:fail:ssh:passphrase]: a key file needs a passphrase,
       and none was given (@racket[missing?]) or it was wrong.}

 @item{@racket[exn:fail:ssh:host-key]: the server's key is not to be
       trusted. The reason is @racket['unknown], @racket['changed],
       @racket['revoked], or @racket['bad-certificate].}

]}
