#lang scribble/doc
@(require scribble/manual
          racket/list
          (for-label openssl
                     openssl/x509
                     openssl/tls-machine
                     (except-in racket sha1-bytes)
                     openssl/sha1
                     openssl/md5
                     openssl/libcrypto
                     openssl/libssl
                     (only-in ffi/unsafe ffi-lib ffi-lib?)))

@(define-syntax-rule (define-racket/base sha1-bytes-id)
   (begin
     (require (for-label (only-in racket/base sha1-bytes)))
     (define sha1-bytes-id @racket[sha1-bytes])))
@(define-racket/base racket:sha1-bytes)

@(define alpn-url
   "https://en.wikipedia.org/wiki/Application-Layer_Protocol_Negotiation")

@title{OpenSSL: Secure Communication}

@defmodule[openssl]

The @racketmodname[openssl] library provides glue for the OpenSSL
library with the Racket port system. It provides functions nearly
identically to the standard TCP subsystem in Racket, plus a
generic @racket[ports->ssl-ports] interface.

To use this library, you will need OpenSSL installed on your machine,
but on many platforms the necessary libraries are included with the OS
or with the Racket distribution. In particular:

@itemize[

@item{For Windows, @racketmodname[openssl] depends on
@filepath{libeay32.dll} and @filepath{ssleay32.dll}, which are
included in the Racket distribution for Windows.}

@item{For Mac OS, @racketmodname[openssl] depends on
@filepath{libssl.dylib} and @filepath{libcrypto.dylib}. Although those
libraries are provided by Mac OS 10.2 and later, their use is
deprecated, so the Racket distribution for Mac OS includes newer
versions.}

@item{For Unix, @racketmodname[openssl] depends on
@filepath{libssl.so} and @filepath{libcrypto.so}, which must be
installed in a standard library location or in a directory listed by
@envvar{LD_LIBRARY_PATH}. These libraries are included in many OS
distributions.}

]

@defthing[ssl-available? boolean?]{

A boolean value that reports whether the system OpenSSL library was
successfully loaded. Calling @racket[ssl-connect], @|etc| when this
value is @racket[#f] (library not loaded) will raise an exception.}


@defthing[ssl-load-fail-reason (or/c #f string?)]{

Either @racket[#f] (when @racket[ssl-available?] is @racket[#t]) or an
error string (when @racket[ssl-available?] is @racket[#f]).}

@; ----------------------------------------------------------------------

@section{TCP-like Client Procedures}

Use @racket[ssl-connect] or @racket[ssl-connect/enable-break] to
create an SSL connection over TCP. To create a secure connection,
supply the result of @racket[ssl-secure-client-context] or create a
client context with @racket[ssl-make-client-context] and configure it
using the functions described in @secref["cert-procs"].

@defproc[(ssl-connect [hostname string?]
                      [port-no (integer-in 1 65535)]
                      [client-protocol
                       (or/c ssl-client-context? ssl-protocol-symbol/c)
                       'auto]
                      [#:alpn alpn-protocols (listof bytes?) null])
         (values input-port? output-port?)]{

Connect to the host given by @racket[hostname], on the port given by
@racket[port-no]. This connection will be encrypted using SSL.  The
return values are as for @racket[tcp-connect]: an input port and an
output port.

The default @racket['auto] protocol is @bold{insecure}. Use
@racket['secure] for a secure connection. See
@racket[ssl-secure-client-context] for details.

The optional @racket[client-protocol] argument determines which
encryption protocol is used, whether the server's certificate is
checked, etc. The argument can be either a client context created by
@racket[ssl-make-client-context] a symbol specifying the protocol to
use; see @racket[ssl-make-client-context] for further details,
including the meanings of the protocol symbols.

Closing the resulting output port does not send a shutdown message to
the server. See also @racket[ports->ssl-ports].

If hostname verification is enabled (see
@racket[ssl-set-verify-hostname!]), the peer's certificate is checked
against @racket[hostname].

If @racket[alpn-protocols] is not empty, the client attempts to use
@hyperlink[alpn-url]{ALPN} to negotiate the application-level
protocol. The protocols should be listed in order of preference, and
each protocol must be a byte string with a length between 1 and 255
(inclusive). See also @racket[ssl-get-alpn-selected].

@;{
See `enforce-retry?' in "mzssl.rkt", currently set to #f so that this
paragraph does not apply:
Beware that the SSL protocol allows reading or writing in only one
direction at a time. If you request data from the input port, then
data cannot be written to the output port (i.e., attempting to write
will block) until the other end of the connection responds to the
read. Even merely checking for input data --- using
@racket[byte-ready?], for example --- commits the connection to
reading, and the other end must respond with a (possibly zero-length)
answer. Protocols that work with SSL, such as IMAP, have a
well-defined communication pattern, where theres no question of
whether the other end is supposed to be sending or reading data.
}

@history[#:changed "6.3.0.12" @elem{Added @racket['secure] for
                                    @racket[client-protocol].}
         #:changed "8.0.0.13" @elem{Added @racket[#:alpn] argument.}]}

@defproc[(ssl-connect/enable-break
          [hostname string?]
	  [port-no (integer-in 1 65535)]
	  [client-protocol
	   (or/c ssl-client-context? ssl-protocol-symbol/c)
           'auto])
         (values input-port? output-port?)]{

Like @racket[ssl-connect], but breaking is enabled while trying to
connect.}


@defproc[(ssl-secure-client-context)
         ssl-client-context?]{

Returns a client context that verifies certificates using the default
verification sources from @racket[(ssl-default-verify-sources)],
verifies hostnames, and avoids using weak ciphers. The result is
essentially equivalent to the following:

@racketblock[
(let ([ctx (ssl-make-client-context 'auto)])
  (code:comment "Load default verification sources (root certificates)")
  (ssl-load-default-verify-sources! ctx)
  (code:comment "Require certificate verification")
  (ssl-set-verify! ctx #t)
  (code:comment "Require hostname verification")
  (ssl-set-verify-hostname! ctx #t)
  (code:comment "No weak cipher suites")
  (ssl-set-ciphers! ctx "DEFAULT:!aNULL:!eNULL:!LOW:!EXPORT:!SSLv2")
  (code:comment "Seal context so further changes cannot weaken it")
  (ssl-seal-context! ctx)
  ctx)
]

The context is cached, so different calls to
@racket[ssl-secure-client-context] return the same context unless
@racket[(ssl-default-verify-sources)] has changed.

Note that @racket[(ssl-secure-client-context)] returns a sealed
context, so it is not possible to add a private key and certificate
chain to it. If client credentials are required, use
@racket[ssl-make-client-context] instead.
}


@defproc[(ssl-make-client-context
          [protocol ssl-protocol-symbol/c 'auto]
          [#:private-key private-key
                         (or/c (list/c 'pem path-string?)
                               (list/c 'pem-data bytes?)
                               (list/c 'der path-string?)
                               #f)
                         #f]
          [#:certificate-chain certificate-chain (or/c path-string? #f) #f])
         ssl-client-context?]{

Creates a context to be supplied to @racket[ssl-connect]. The context
is @bold{insecure} unless @racket['secure] is supplied or additional steps are taken; see
@racket[ssl-secure-client-context] for details.

The client context identifies a communication protocol (as selected by
@racket[protocol]), and also holds certificate information (i.e., the
client's identity, its trusted certificate authorities, etc.). See the
section @secref["cert-procs"] below for more information on
certificates.

The @racket[protocol] should be one of the following:
@itemize[
@item{@racket['secure] : Equivalent to @racket[(ssl-secure-client-context)].}
@item{@racket['auto] : Automatically negotiates the protocol version
from those that this library considers sufficiently secure---currently
TLS versions 1.2 and 1.3, but subject to change.}
@item{@racket['tls12] : Only TLS protocol version 1.2.}
@item{@racket['tls13] : Only TLS protocol version 1.3.}
]
The following @racket[protocol] symbols are deprecated:
@itemlist[
@item{@racket['sslv2-or-v3] : Alias for @racket['auto]. Note that
despite the name, neither SSL 2.0 nor 3.0 are considered sufficiently
secure, so this @racket[protocol] no longer allows either of them.}
@item{@racket['sslv2] : SSL protocol version 2.0. @bold{Deprecated by RFC 6176 (2011).}
Not supported: creating a context raises @racket[exn:fail].}
@item{@racket['sslv3] : SSL protocol version 3.0. @bold{Deprecated by RFC 7568 (2015).}
Not supported: creating a context raises @racket[exn:fail].}
@item{@racket['tls] : Formerly only TLS protocol version 1.0. @bold{Deprecated by RFC 8996 (2021).}
TLS 1.0 is not implemented; the symbol is accepted and selects only TLS protocol version 1.2.}
@item{@racket['tls11] : Formerly only TLS protocol version 1.1. @bold{Deprecated by RFC 8996 (2021).}
TLS 1.1 is not implemented; the symbol is accepted and selects only TLS protocol version 1.2.}
]

A protocol symbol has the same meaning for a server context (see
@racket[ssl-make-server-context]): a context for a single protocol
version refuses a peer that does not offer that version.

Not all protocol versions are supported by all servers. The
@racket['secure] and @racket['auto] options offer broad compatibility at a reasonable level
of security. Note that the security of connections depends on more
than the protocol version; see @racket[ssl-secure-client-context] for
details. See also
@racket[supported-client-protocols] and
@racket[supported-server-protocols].

If @racket[private-key] and @racket[certificate-chain] are provided,
they are loaded into the context using @racket[ssl-load-private-key!]
and @racket[ssl-load-certificate-chain!], respectively. Client
credentials are rarely used with HTTPS, but they are occasionally used
in other kind of servers.

@history[
#:changed "6.1" @elem{Added @racket['tls11] and @racket['tls12].}
#:changed "6.1.1.3" @elem{Default to new @racket['auto] and disabled SSL
                          2.0 and 3.0 by default.}
#:changed "6.3.0.12" @elem{Added @racket['secure].}
#:changed "7.3.0.10" @elem{Added @racket[#:private-key] and @racket[#:certificate-chain]
arguments.}
#:changed "8.11.1.4" @elem{Added the @racket['pem-data] method for @racket[private-key].}
]}

@defthing[ssl-protocol-symbol/c contract?
          #:value (or/c 'secure 'auto 'sslv2-or-v3
                        'sslv2 'sslv3 'tls 'tls11 'tls12 'tls13)]{

Contract for symbols representing SSL/TLS protocol versions. See
@racket[ssl-make-client-context] for an explanation of how the symbols are
interpreted.

@history[
#:added "8.6.0.4"
#:changed "8.6.0.4" @elem{Added @racket['tls13].}
]}

@defproc[(supported-client-protocols)
         (listof ssl-protocol-symbol/c)]{

Returns a list of the protocol symbols that
@racket[ssl-make-client-context] accepts: currently @racket['secure],
@racket['auto], @racket['sslv2-or-v3], @racket['tls], @racket['tls11],
@racket['tls12] and @racket['tls13]. A symbol in the list is not a
statement about a protocol version: @racket['tls] and @racket['tls11]
are accepted but select only TLS 1.2, since TLS 1.0 and 1.1 are not
implemented (see @racket[ssl-make-client-context]). The symbols
@racket['sslv2] and @racket['sslv3] are not in the list; creating a
context with one of them raises @racket[exn:fail].

@history[#:changed "6.3.0.12" @elem{Added @racket['secure].}]}


@defproc[(ssl-client-context? [v any/c]) boolean?]{

Returns @racket[#t] if @racket[v] is a value produced by
@racket[ssl-make-client-context], @racket[#f] otherwise.

@history[#:added "6.0.1.3"]}

@defproc[(ssl-max-client-protocol) (or/c ssl-protocol-symbol/c #f)]{

Returns the most recent SSL/TLS protocol version supported by the
current platform for client connections.

@history[#:added "6.1.1.3"]
}

@defproc[(ssl-protocol-version [p ssl-port?])
         ssl-protocol-symbol/c]{

Returns a symbol representing the SSL/TLS protocol version negotiated for the
connection represented by @racket[p].

@history[#:added "8.6.0.4"]}

@; ----------------------------------------------------------------------

@section{TCP-like Server Procedures}

@defproc[(ssl-listen
	  [port-no listen-port-number?]
	  [queue-k exact-nonnegative-integer? 5]
	  [reuse? any/c #f]
	  [hostname-or-#f (or/c string? #f) #f]
	  [server-protocol
	   (or/c ssl-server-context?  ssl-protocol-symbol/c)
           'auto])
	 ssl-listener?]{

Like @racket[tcp-listen], but the result is an SSL listener. The extra optional
@racket[server-protocol] is as for @racket[ssl-connect], except that a
context must be a server context instead of a client context, and
@racket['secure] is simply an alias for @racket['auto].

Call @racket[ssl-load-certificate-chain!] and
@racket[ssl-load-private-key!] to avoid a @emph{no shared cipher}
error on accepting connections. The file @filepath{test.pem} in the
@filepath{openssl} collection is a suitable argument for both calls
when testing. Since @filepath{test.pem} is public, however, such a
test configuration obviously provides no security.

An SSL listener is a synchronizable value (see @racket[sync]). It is
ready---with itself as its value---when the underlying TCP listener is
ready. At that point, however, accepting a connection with
@racket[ssl-accept] may not complete immediately, because
further communication is needed to establish the connection.

@history[#:changed "6.3.0.12" @elem{Added @racket['secure].}]}


@deftogether[(
  @defproc[(ssl-close [listener ssl-listener?]) void?]
  @defproc[(ssl-listener? [v any/c]) boolean?])]{

Analogous to @racket[tcp-close] and @racket[tcp-listener?].}

@deftogether[(
  @defproc[(ssl-accept [listener ssl-listener?])
           (values input-port? output-port?)]
  @defproc[(ssl-accept/enable-break [listener ssl-listener?])
           (values input-port? output-port?)])]{

Analogous to @racket[tcp-accept].

Closing the resulting output port does not send a shutdown message to
the client. See also @racket[ports->ssl-ports].

See also @racket[ssl-connect] about the limitations of reading and
writing to an SSL connection (i.e., one direction at a time).

The @racket[ssl-accept/enable-break] procedure is analogous to
@racket[tcp-accept/enable-break].}


@defproc[(ssl-abandon-port [p ssl-port?]) void?]{

Analogous to @racket[tcp-abandon-port].}


@defproc[(ssl-port-status [p ssl-port?])
         (or/c 'open 'close-notify 'eof 'error)]{

Reports how the connection of @racket[p] stands. An SSL input port
produces @racket[eof] both when the peer has ended its data with a
@tt{close_notify} alert and when the underlying port has ended without
one. In the second case the end may have been forged, or data may have
been lost, so a protocol that does not itself mark the end of its data
should check the status after it has read the @racket[eof]:

@itemlist[

@item{@racket['close-notify]: the peer sent @tt{close_notify}; the data
read is complete.}

@item{@racket['eof]: the underlying port ended without
@tt{close_notify}; the data may be truncated. Peers that do not send
@tt{close_notify} exist: a server made by this library sends one only
with @racket[#:shutdown-on-close?], and after the peer's own
@tt{close_notify} only with @racket[#:close-original?] as well and if the
underlying port accepts it immediately (see @racket[ports->ssl-ports]).}

@item{@racket['error]: the connection ended with a fatal alert, sent or
received, or it is unusable because a thread was killed while using
it.}

@item{@racket['open]: none of the above has been seen so far.}

]

The status is the connection's, for either of its ports, and it is the
state of the input as received from the underlying port, which can be
ahead of what the program has read.

@history[#:added "9.3.42"]}


@defproc[(ssl-addresses [p (or/c ssl-port? ssl-listener?)]
                        [port-numbers? any/c #f])
         (or/c (values string? string?)
               (values string? port-number? string? listen-port-number?))]{

Analogous to @racket[tcp-addresses].}


@defproc[(ssl-port? [v any/c]) boolean?]{

Returns @racket[#t] of @racket[v] is an SSL port produced by
@racket[ssl-connect], @racket[ssl-connect/enable-break],
@racket[ssl-accept], @racket[ssl-accept/enable-break], or
@racket[ports->ssl-ports].}


@defproc[(ssl-make-server-context
          [protocol ssl-protocol-symbol/c 'auto]
          [#:private-key private-key
                         (or/c (list/c 'pem path-string?)
                               (list/c 'pem-data bytes?)
                               (list/c 'der path-string?)
                               #f)
                         #f]
          [#:certificate-chain certificate-chain (or/c path-string? #f) #f])
         ssl-server-context?]{

Like @racket[ssl-make-client-context], but creates a server context.
For a server context, the @racket['secure] protocol is the same as
@racket['auto].

If @racket[private-key] and @racket[certificate-chain] are provided,
they are loaded into the context using @racket[ssl-load-private-key!]
and @racket[ssl-load-certificate-chain!], respectively.

@history[
#:changed "6.3.0.12" @elem{Added @racket['secure].}
#:changed "7.3.0.10" @elem{Added @racket[#:private-key] and @racket[#:certificate-chain]
arguments.}
#:changed "8.11.1.4" @elem{Added the @racket['pem-data] method for @racket[private-key].}
]}


@defproc[(ssl-server-context? [v any/c]) boolean?]{

Returns @racket[#t] if @racket[v] is a value produced by
@racket[ssl-make-server-context], @racket[#f] otherwise.}

@defproc[(supported-server-protocols)
         (listof ssl-protocol-symbol/c)]{

Returns a list of the protocol symbols that
@racket[ssl-make-server-context] accepts; it is the same list as
@racket[supported-client-protocols] returns, with the same meaning.

@history[#:added "6.0.1.3"
         #:changed "6.3.0.12" @elem{Added @racket['secure].}]}

@defproc[(ssl-max-server-protocol) (or/c ssl-protocol-symbol/c #f)]{

Returns the most recent SSL/TLS protocol version supported by the
current platform for server connections.

@history[#:added "6.1.1.3"]
}

@; ----------------------------------------------------------------------

@section{SSL-wrapper Interface}

An SSL input port is meant for one reading thread at a time. On Racket
CS, two threads that read or peek the same SSL input port concurrently
can lose bytes or see them out of order; use a lock around the reads,
or one thread that reads and hands the data on.

An SSL output port that waits for its underlying port also takes
input from the peer, so that protocol messages are answered. The
application data that arrives that way is held for the SSL input
port up to a bound (64 kilobytes; 16 megabytes while a renegotiation
or a client-certificate request is in progress). At the bound the
write waits until the application reads or the underlying port
accepts output. Two peers that each write a large amount before
reading anything therefore both wait until one of them reads, as they
would on the underlying ports alone.

After a fatal alert, sent or received, the connection carries nothing
more: writing to the SSL output port raises @racket[exn:fail:network],
and so does reading from the input port once the data already received
has been read. Flushing and closing the ports do not raise. Data written
before the alert arrived may have been lost.

@history[#:changed "9.3.42" @elem{A write after a fatal alert raises
                                  instead of being ignored.}]

@defproc[(ports->ssl-ports
           [input-port input-port?]
	   [output-port output-port?]
           [#:mode mode (or/c 'connect 'accept) 'accept]
	   [#:context context
                      (or/c ssl-client-context? ssl-server-context?)
                      ((if (eq? mode 'accept)
                           ssl-make-server-context 
                           ssl-make-client-context)
                       protocol)]
	   [#:encrypt protocol ssl-protocol-symbol/c 'auto]
	   [#:close-original? close-original? any/c #f]
	   [#:shutdown-on-close? shutdown-on-close? any/c #f]
	   [#:error/ssl error procedure? error]
           [#:hostname hostname (or/c string? #f) #f]
           [#:alpn alpn-protocols (listof bytes?) null])
         (values input-port? output-port?)]{

Returns two values---an input port and an output port---that
implement the SSL protocol over the given input and output port. (The
given ports should be connected to another process that runs the SSL
protocol.)

The @racket[mode] argument can be @racket['connect] or
@racket['accept]. The mode determines how the SSL protocol is
initialized over the ports, either as a client or as a server. As with
@racket[ssl-listen], in @racket['accept] mode, supply a
@racket[context] that has been initialized with
@racket[ssl-load-certificate-chain!] and
@racket[ssl-load-private-key!] to avoid a @emph{no shared cipher}
error.

The @racket[context] argument should be a client context for
@racket['connect] mode or a server context for @racket['accept]
mode. If it is not supplied, a context is created using the protocol
specified by a @racket[protocol] argument.

If the @racket[protocol] argument is not supplied, it defaults to
@racket['auto]. See @racket[ssl-make-client-context] for
further details (including all options and the meanings of the
protocol symbols).  This argument is ignored if a @racket[context]
argument is supplied.

If @racket[close-original?] is true, then when both SSL ports are
closed, the given input and output ports are automatically closed.

If @racket[shutdown-on-close?] is true, then when the output SSL port
is closed, it sends a shutdown message to the other end of the SSL
connection. When shutdown is enabled, closing the
output port can fail if the given output port becomes unwritable
(e.g., because the other end of the given port has been closed by
another process). After a shutdown message from the other end, the
message is sent only if @racket[close-original?] is true, because the
other end need not read it, and it would be left in front of whatever is
written to the given output port next. Closing the output port then does
not wait to send the message: if the given output port does not accept it
immediately, the message is lost, which is not an error.

The @racket[error] argument is an error procedure to use for raising
communication errors. The default is @racket[error], which raises
@racket[exn:fail]; in contrast, @racket[ssl-accept] and
@racket[ssl-connect] use an error function that raises
@racket[exn:fail:network].

See also @racket[ssl-connect] about the limitations of reading and
writing to an SSL connection (i.e., one direction at a time).

If hostname verification is enabled (see
@racket[ssl-set-verify-hostname!]), the peer's certificate is checked
against @racket[hostname].

If @racket[alpn-protocols] is not empty and @racket[mode] is
@racket['connect], then the client attempts to use
@hyperlink[alpn-url]{ALPN}; see also @racket[ssl-connect] and
@racket[ssl-get-alpn-selected]. If @racket[alpn-protocols] is not
empty and @racket[mode] is @racket['accept], an exception
(@racket[exn:fail]) is raised; use @racket[ssl-set-server-alpn!] to set
the ALPN protocols for a server context.

@history[#:changed "8.0.0.13" @elem{Added @racket[#:alpn] argument.}]}

@; ----------------------------------------------------------------------

@section[#:tag "cert-procs"]{Context Procedures}

@defproc[(ssl-load-verify-source!
	    [context (or/c ssl-client-context? ssl-server-context?)]
            [src (or/c path-string?
                       (list/c 'directory path-string?)
                       (list/c 'win32-store string?)
                       (list/c 'macosx-keychain (or/c #f path-string?)))]
            [#:try? try? any/c #f])
         void?]{

Loads verification sources from @racket[src] into
@racket[context]. Currently, only certificates are loaded; the
certificates are used to verify the certificates of a connection
peer. Call this procedure multiple times to load multiple sets of
trusted certificates.

The following kinds of verification sources are supported:

@itemlist[

@item{If @racket[src] is a path or string, it is treated as a PEM file
containing root certificates. The file is loaded immediately.

A @tt{TRUSTED CERTIFICATE} block (as written by @tt{openssl x509
-addtrust}/@tt{-addreject} with @tt{-trustout}) carries trust settings,
which are applied as libssl applies them: the certificate is rejected
for a purpose (server or client authentication) that its reject list
names, directly or as @tt{anyExtendedKeyUsage}, and for a purpose that
its trust list (when it has one) does not name; otherwise it is a root
certificate like any other. A rejected certificate is not used as a
root, and a certificate path that contains it fails verification, also
when the peer presents its own copy of it (certificates are matched by
subject and public key). A block whose trust settings do not parse is
ignored.}

@item{If @racket[src] is @racket[(list 'directory _dir)], then
@racket[_dir] should contain PEM files with hashed symbolic links (see
the @tt{openssl c_rehash} utility). The directory contents are not
loaded immediately; rather, they are searched only when a certificate
needs verification.}

@item{If @racket[src] is @racket[(list 'win32-store _store)], then the
certificates from the store named @racket[_store] are loaded
immediately. Only supported on Windows.}

@item{If @racket[src] is @racket[(list 'macosx-keychain #f)], then a
peer's certificate chain that the other loaded certificates do not
validate is evaluated with the system's trust settings
(@hyperlink["https://developer.apple.com/documentation/security/sectrustevaluatewitherror(_:_:)"]{@tt{SecTrustEvaluateWithError}}),
and accepted if the system trusts it. That evaluation applies what the
system knows beyond its list of root certificates: roots and trust
settings added by an administrator or user, including certificates
marked as never trusted, and the certificate authorities that the
system blocks or considers revoked. It does not download missing
intermediate certificates or contact revocation servers. Hostname
verification is still done as for other sources (see
@racket[ssl-set-verify-hostname!]), and certificates loaded as
distrusted (see @racket[ssl-load-distrusted-certificates!]) are rejected
even when the system trusts the chain. Only supported on Mac OS.}

@item{If @racket[src] is @racket[(list 'macosx-keychain _path)], then
the certificates from the keychain stored at @racket[_path] are loaded
immediately. Only supported on Mac OS.}

]

If @racket[try?] is @racket[#f] and loading @racket[src] fails (for
example, because the file or directory does not exist), then an
exception is raised. If @racket[try?] is a true value, then a load
failure is ignored.

You can use the file @filepath{test.pem} of the @filepath{openssl}
collection for testing purposes. Since @filepath{test.pem} is public,
such a test configuration obviously provides no security.

@history[#:changed "8.4.0.5" @elem{Added @racket[(list 'macosx-keychain #f)]
                             variant.}
         #:changed "9.3.23" @elem{@racket[(list 'macosx-keychain #f)] evaluates
                            chains with the system's trust settings instead of
                            loading the system's root certificates.}
         #:changed "9.0.0.4" @elem{Exposed the @racket[#:try?] argument, which
                             was documented but previously available only internally.}]}

@defparam[ssl-default-verify-sources srcs
          (let ([source/c (or/c path-string?
                                (list/c 'directory path-string?)
                                (list/c 'win32-store string?)
                                (list/c 'macosx-keychain (or/c #f path-string?)))])
            (listof source/c))]{

Holds a list of verification sources, used by
@racket[ssl-load-default-verify-sources!]. The default sources depend
on the platform:

@itemlist[

@item{On Linux, the default sources are determined by the
@tt{SSL_CERT_FILE} and @tt{SSL_CERT_DIR} environment variables, if the
variables are set, or the system-wide default locations otherwise.}

@item{On Mac OS, the default source is the system's trust evaluation:
@racket['(macosx-keychain #f)].}

@item{On Windows, the default sources consist of the system
certificate store for root certificates: @racket['(win32-store
"ROOT")].}

]

@history[#:changed "8.4.0.5" @elem{Changed default source on Mac OS.}
         #:changed "9.3.23" @elem{The Mac OS default source evaluates chains
                            with the system's trust settings.}]}

@defproc[(ssl-load-default-verify-sources!
           [context (or/c ssl-client-context? ssl-server-context?)])
         void?]{

Loads the default verification sources, as determined by
@racket[(ssl-default-verify-sources)], into @racket[context]. Load
failures are ignored, since some default sources may refer to
nonexistent paths.
}

@defproc[(ssl-load-verify-root-certificates!
            [context-or-listener (or/c ssl-client-conntext? ssl-server-context?
                                       ssl-listener?)]
            [pathname path-string?])
         void?]{

Deprecated; like @racket[ssl-load-verify-source!], but only supports
loading certificate files in PEM format.
}

@defproc[(ssl-load-distrusted-certificates!
            [context-or-listener (or/c ssl-client-context? ssl-server-context?
                                       ssl-listener?)]
            [pathname path-string?])
         void?]{

Loads the certificates in the PEM file @racket[pathname] as distrusted
for @racket[context-or-listener]: verification of a peer's certificate
fails when a distrusted certificate is part of its certificate path,
whatever else is trusted, including when the same certificate is also
loaded as a root and when the peer presents its own copy of it.
Certificates are matched by subject and public key, so a distrusted
intermediate or root certificate is rejected in every chain through
it.

The effect is the same as loading the certificates with
@racket[ssl-load-verify-source!] as @tt{TRUSTED CERTIFICATE} blocks that
reject @tt{anyExtendedKeyUsage}. A file that contains no certificates,
or a certificate that does not parse, raises an exception instead of
leaving the distrust list empty.

@history[#:added "9.3.23"]}

@defproc[(ssl-set-ciphers! [context (or/c ssl-client-context? ssl-server-context?)]
                           [cipher-spec string?])
         void?]{

Specifies the cipher suites that can be used in connections created
with @racket[context]. The meaning of @racket[cipher-spec] is the same
as for the
@hyperlink["https://docs.openssl.org/master/man1/openssl-ciphers/"]{@tt{openssl
ciphers} command}, restricted to the suites that are implemented:

@itemlist[

 @item{TLS 1.3: @tt{TLS_AES_128_GCM_SHA256}, @tt{TLS_AES_256_GCM_SHA384},
       @tt{TLS_CHACHA20_POLY1305_SHA256};}

 @item{TLS 1.2 with ECDHE or DHE key exchange and RSA or ECDSA
       authentication: AES-GCM, ChaCha20-Poly1305, and AES-CBC with
       HMAC-SHA1/SHA256/SHA384 (for example @tt{ECDHE-RSA-AES128-GCM-SHA256},
       @tt{DHE-RSA-AES256-SHA256}, @tt{ECDHE-ECDSA-AES128-SHA}).}

]

Suites without forward secrecy (plain RSA key exchange) and other ciphers
are not available; a specification that matches none of the implemented
suites is an error. Aliases such as @tt{ECDHE}, @tt{EDH},
@tt{AESGCM}, @tt{SHA256}, the @tt{!} and @tt{-} prefixes, and @tt{+} for
intersection (@tt{"AES+EDH"}) are supported. Finite-field DHE uses
well-known safe primes only: a server sends the RFC 7919 group
@tt{ffdhe2048}, and a client accepts the RFC 7919 groups ffdhe2048/3072/4096
and the RFC 3526 MODP groups 14/15/16 (2048/3072/4096 bits) with
generator 2, rejecting any other parameters. CBC suites use
encrypt-then-MAC (RFC 7366) when the peer supports it.
}

@defproc[(ssl-seal-context! [context (or/c ssl-client-context? ssl-server-context?)])
         void?]{

Seals @racket[context], preventing further modifications. After a
context is sealed, passing it to functions such as
@racket[ssl-set-verify!] and
@racket[ssl-load-verify-root-certificates!] results in an error.}

@defproc[(ssl-load-certificate-chain!
           [context-or-listener (or/c ssl-client-context? ssl-server-context?
				      ssl-listener?)]
	   [pathname path-string?])
         void?]{

Loads a PEM-format certification chain file for connections to made
with the given server context (created by
@racket[ssl-make-server-context]) or listener (created by
@racket[ssl-listen]). A certificate chain can also be loaded into a
client context (created by @racket[ssl-make-client-context]) when
connecting to a server requiring client credentials, but that
situation is uncommon.

This chain is used to identify the client or server when it connects
or accepts connections. Loading a chain overwrites the old chain. Also
call @racket[ssl-load-private-key!] to load the certificate's
corresponding key.

You can use the file @filepath{test.pem} of the @filepath{openssl}
collection for testing purposes. Since @filepath{test.pem} is public,
such a test configuration obviously provides no security.
}

@defproc[(ssl-load-private-key!
	  [context-or-listener (or/c ssl-client-context? ssl-server-context?
				     ssl-listener?)]
	  [path-or-data (or/c path-string? (list/c 'data bytes?))]
	  [rsa? any/c #t]
	  [asn1? any/c #f])
         void?]{

Loads the first private key from @racket[path-or-data] for the given
context or listener. The key goes with the certificate that identifies
the client or server. Like @racket[ssl-load-certificate-chain!], this
procedure is usually used with server contexts or listeners, seldom
with client contexts.

Keys may be RSA (1024 to 16384 bits), EC on P-256, P-384 or P-521, or
Ed25519, in PKCS#1, SEC1 or PKCS#8 form, PEM by default or DER when @racket[asn1?] is true
(PKCS#8 may be PBES2-encrypted, see @racket[#:password]); the
certificate's key type decides the signature scheme offered to peers.
The @racket[rsa?] argument is accepted for compatibility and ignored.
An EC key must identify its curve: by named or explicit parameters, or,
for a SEC1 key without parameters, by a public key that is the P-256
point of its private key. A key that carries neither is rejected, as
OpenSSL rejects it; @racket[read-ec-private-key] reads such a key and
reports its curve as unknown.

If @racket[path-or-data] is a @tech[#:doc '(lib "scribblings/reference/reference.scrbl")]{
path or string}, the private key is loaded from a file at the given
path. Otherwise, @racket[path-or-data] must be a list of the form
@racket[(list 'data _data-bytes)], and the key is parsed from
@racket[_data-bytes] directly.

If @racket[rsa?] is @racket[#t] (the default), the first RSA key is
read (i.e., non-RSA keys are skipped). If @racket[asn1?] is
@racket[#t], the file is parsed as ASN1 format instead of PEM. Currently
@racket[asn1?] parsing is only supported with when @racket[path-or-data]
is a @racket[path-string?].

You can use the file @filepath{test.pem} of the @filepath{openssl}
collection for testing purposes. Since @filepath{test.pem} is public,
such a test configuration obviously provides no security.

@history[#:changed "8.11.1.4" @elem{Added support for specifying key
           data directly by providing a list of the form
           @racket[(list 'data _data-bytes)] for @racket[path-or-data].}]}

@defproc[(ssl-load-suggested-certificate-authorities!
	  [context-or-listener (or/c ssl-client-context? ssl-server-context?
				     ssl-listener?)]
	  [pathname path-string?])
          void?]{

Loads a PEM-format file containing certificates that are used by a
server. The certificate list is sent to a client when the server
requests a certificate as an indication of which certificates the
server trusts.

Loading the suggested certificates does not imply trust, however; any
certificate presented by the client will be checked using the trusted
roots loaded by @racket[ssl-load-verify-root-certificates!].

You can use the file @filepath{test.pem} of the @filepath{openssl}
collection for testing purposes where the peer identifies itself using
@filepath{test.pem}.}

@deftogether[[
@defproc[(ssl-server-context-enable-dhe!
           [context ssl-server-context?]
           [dh-param (or/c path-string? bytes?) ssl-dh4096-param-bytes])
         void?]
@defproc[(ssl-server-context-enable-ecdhe!
           [context ssl-server-context?]
           [curve-name symbol? 'ignored])
         void?]
]]{

@bold{Deprecated.} Provided for backwards compatibility only. These procedures
have no effect on @racket[context], but they log a warning if called.

Ciphers supporting
@hyperlink["http://en.wikipedia.org/wiki/Forward_secrecy"]{perfect forward
secrecy} via ephemeral Diffie-Hellman (DHE) or ephemeral elliptic-curve
Diffie-Hellman (ECDHE) key exchange are enabled by default, with automatic
selection of key-exchange groups. Customization of the groups (DH parameters
and EC curves) is no longer supported.

@history[#:changed "7.7.0.4" @elem{Allow a byte string as the @racket[dh-param]
                                   argument to @racket[ssl-server-context-enable-dhe!].}
         #:changed "8.14.0.2" @elem{Deprecated, changed to have no effect.}]}

@defthing[ssl-dh4096-param-bytes bytes?]{

@bold{Deprecated.} Provided for backwards compatibility only. Defined as
@racket[#""]. See @racket[ssl-server-context-enable-dhe!].

@history[#:changed "7.7.0.4" @elem{Added as a replacement for
                                   @racketidfont{ssl-dh4096-param-path}.}
         #:changed "8.14.0.2" @elem{Deprecated, redefined to empty byte string.}]}

@defproc[(ssl-set-server-name-identification-callback!
           [context ssl-server-context?]
           [callback (string? . -> . (or/c ssl-server-context? #f))])
         void?]{

Provides an SSL server context with a procedure it can use for switching
to alternative contexts on a per-connection basis. The procedure is given
the hostname the client was attempting to connect to, to use as the basis
for its decision.

The client sends this information via the TLS
@hyperlink["http://en.wikipedia.org/wiki/Server_Name_Indication"]{Server Name Identification}
extension, which was created to allow @hyperlink["http://en.wikipedia.org/wiki/Virtual_hosting"]{virtual hosting}
for secure servers.

The suggested use is to prepare the appropriate server contexts,
define a single callback which can dispatch between them, and then
apply it to all the contexts before sealing them. A minimal example:

@racketblock[
  (define ctx-a (ssl-make-server-context 'tls))
  (define ctx-b (ssl-make-server-context 'tls))
  ...
  (ssl-load-certificate-chain! ctx-a "cert-a.pem")
  (ssl-load-certificate-chain! ctx-b "cert-b.pem")
  ...
  (ssl-load-private-key! ctx-a "key-a.pem")
  (ssl-load-private-key! ctx-b "key-b.pem")
  ...
  (define (callback hostname)
    (cond [(equal? hostname "a") ctx-a]
          [(equal? hostname "b") ctx-b]
          ...
          [else #f]))
  (ssl-set-server-name-identification-callback! ctx-a callback)
  (ssl-set-server-name-identification-callback! ctx-b callback)
  ...
  (ssl-seal-context! ctx-a)
  (ssl-seal-context! ctx-b)
  ...
  (ssl-listen 443 5 #t #f ctx-a)
]

If the callback returns @racket[#f], the connection attempt will continue,
using the original server context.

}

@defproc[(ssl-load-pkcs12! [context-or-listener (or/c ssl-client-context? ssl-server-context?
                                                      ssl-listener?)]
                          [path-or-data (or/c path-string? (list/c 'data bytes?))]
                          [#:password password (or/c string? bytes? #f) #f])
         void?]{

Loads an identity -- the private key and the certificate chain -- from a
PKCS#12 bundle (a @filepath{.p12} or @filepath{.pfx} file, or its bytes
as @racket[(list 'data bytes)]) into the given context or listener,
decrypting it with @racket[password] when it is protected. This is a
convenient form of @racket[ssl-load-private-key!] plus
@racket[ssl-load-certificate-chain!], typically used for a client
identity.

@history[#:added "9.3.9"]}

@defproc[(ssl-set-server-alpn! [context ssl-server-context?]
                               [alpn-protocols (listof bytes?)]
                               [allow-no-match? boolean? #t])
         void?]{

Sets the @hyperlink[alpn-url]{ALPN} protocols supported by the server
context. The protocols are listed in order of preference,
most-preferred first. That is, when a client connects, the server
selects the first protocol in its @racket[alpn-protocols] that is
supported by the client. If the client does not use ALPN, then the
connection is accepted and no protocol is selected. If the client uses
ALPN but has no protocols in common with the server, then if
@racket[allow-no-match?] is true, the connection is accepted and no
protocol is selected; if @racket[allow-no-match?]  is false, then the
connection is refused.

@history[#:added "8.4.0.5"]}

@defproc[(ssl-set-keylogger! [context (or/c ssl-server-context? ssl-client-context?)]
                             [logger (or/c #f logger?)]) void?]{

Instructs the @racket[context] to log a message to @racket[logger]
whenever TLS key material is generated or received.  The message is
logged with its level set to @racket['debug], its topic set to
@racket['openssl-keylogger], and its associated data is a byte string
representing the key material.  When @racket[logger] is @racket[#f],
the context is instructed to stop logging this information.

@bold{Warning:} if @racket[logger] has any ancestors, then this
information may also be available to them, depending on the logger's
propagation settings.

Debugging is the typical use case for this functionality.  The owner
of a context can use it to write key material to a file to be consumed
by tools such as Wireshark.  In the following example, anyone with
access to @filepath{keylogfile.txt} is able to decrypt connections made via
@racket[ctx]:

@racketblock[
  (define out
    (open-output-file
     #:exists 'append
     "keylogfile.txt"))
  (define logger
    (make-logger))
  (void
   (thread
    (lambda ()
      (define receiver
        (make-log-receiver logger 'debug 'openssl-keylogger))
      (let loop ()
        (match-define (vector _ _ key-data _)
          (sync receiver))
        (write-bytes key-data out)
        (newline out)
        (flush-output out)
        (loop)))))

  (define ctx (ssl-make-client-context 'auto))
  (ssl-set-keylogger! ctx logger)
]

@history[#:added "8.7.0.8"]}

@; ----------------------------------------------------------------------
@section[#:tag "peer-verif"]{Peer Verification}

@defproc[(ssl-set-verify! [clp (or/c ssl-client-context? ssl-server-context?
                                     ssl-listener? ssl-port?)]
                          [on? any/c])
         void?]{

Requires certificate verification on the peer SSL connection when
@racket[on?] is @racket[#t]. If @racket[clp] is an SSL port, then the
peer is asked for its certificate immediately, and an exception is
raised immediately if certificate verification fails. If @racket[clp] is a
context or listener, certification verification happens on each
subsequent connection using the context or listener.

Asking an established connection for a certificate is possible only on
the server side. On a TLS 1.3 connection it is post-handshake
authentication (RFC 8446 section 4.6.2; the client must have been made by
this library or another one that offers it). On a TLS 1.2 connection the
server renegotiates (RFC 5746 secure renegotiation): it sends a
@tt{HelloRequest} and runs a new handshake inside the protected
connection, asking for the client's certificate; clients made by this
library answer it, as do OpenSSL clients. In both cases the call returns
once the client has answered; other threads keep reading and writing the
port meanwhile (a TLS 1.2 renegotiation runs inside the established
connection, so application data flows during it), and the context shared
with the port's listener is left unchanged. A renegotiation that the client asks for is
declined with a @tt{no_renegotiation} warning.

The client's answer comes after the application data that the client had
already sent. The call takes that data in and keeps it for readers of the
port, up to 16 MiB of unread data; if the answer has not arrived by then,
the connection is ended with a fatal alert and an exception is raised
(the data received so far can still be read). A caller that expects more
than that in transit needs a thread that reads the port during the call.
The same limit applies to a TLS 1.2 client's write while it answers a
server's @tt{HelloRequest}.

A certificate that the peer presents must verify; with
@racket[ssl-set-verify!] a peer that presents none is rejected as well.
Verification builds a path from the peer's certificate to a loaded trust
anchor (the presented certificates may be in any order and may include
unused ones) and applies the RFC 5280 checks that libssl applied for TLS
peers: validity period, issuer CA flag and @tt{keyCertSign} key usage,
path length constraints, name constraints, @tt{extendedKeyUsage}
(@tt{serverAuth} for a server, @tt{clientAuth} for a client, when the
extension is present), the end entity's @tt{keyUsage}, and rejection of
unknown critical extensions. Revocation is checked only through OCSP
stapling (see @racket[ssl-set-revocation-check!]).

The path must end at a self-signed trust anchor, as with libssl
verifying without partial chains. A certificate loaded as a trust
anchor that is not self-signed, such as an intermediate CA certificate
or the peer's own CA-issued certificate, is used only as an issuer on
the path, and its own issuer must still be found among the trust
anchors or the presented certificates. The exception, as in libssl, is
a certificate whose trust settings name the purpose (a
@tt{TRUSTED CERTIFICATE} written with @tt{openssl x509 -addtrust}; see
@racket[ssl-load-verify-root-certificates!]): it ends the path whether
or not it is self-signed. To accept a path that ends at some other
certificate that is not self-signed, leave verification off and inspect
@racket[ssl-peer-verify-result], which reports where the path ends.

Enabling verification also requires, at a minimum, designating trusted
certificate authorities with @racket[ssl-load-verify-source!].

Verifying the certificate is not sufficient to prevent attacks by
active adversaries, such as
@hyperlink["http://en.wikipedia.org/wiki/Man-in-the-middle_attack"]{man-in-the-middle
attacks}.  See also @racket[ssl-set-verify-hostname!].
}


@defproc[(ssl-try-verify! [clp (or/c ssl-client-context? ssl-server-context?
                                     ssl-listener? ssl-port?)] 
                          [on? any/c])
         void?]{

Like @racket[ssl-set-verify!], but a peer that presents no certificate
is accepted, and the connection continues unverified; a certificate that
is presented must still verify. Use @racket[ssl-peer-verified?] to determine
whether verification succeeded.}


@defproc[(ssl-peer-verified? [p ssl-port?]) boolean?]{

Returns @racket[#t] if the peer of SSL port @racket[p] has presented a
valid and verified certificate, @racket[#f] otherwise.}

@defproc[(ssl-peer-certificate-chain [p ssl-port?]) (listof bytes?)]{

Returns the certificates that the peer of @racket[p] presented,
DER-encoded, in the order the peer sent them (its own certificate
first), or @racket['()] if the peer presented none. On a resumed
session the result is the chain presented in the original handshake;
after a certificate request on an established connection (see
@racket[ssl-set-verify!]) it is the chain sent in answer.

@history[#:added "9.3.14"]}

@defproc[(ssl-peer-verify-result [p ssl-port?]) (or/c path-result? #f)]{

Returns the result of validating the certificate chain that the peer of
@racket[p] presented (see @racket[ssl-peer-certificate-chain]) against
the trust anchors loaded into the connection's context, as
@racket[validate-certificate-path] reports it, with the purpose
@racket['server] when @racket[p] is a client port and @racket['client]
when it is a server port. The result is @racket[#f] if the peer
presented no certificate.

The chain is validated on every connection on which the peer presents a
certificate, whether or not the context enforces verification, and the
result only reports what was found; it does not change what
@racket[ssl-peer-verified?] returns or whether the connection proceeds.
The two can differ: any loaded trust anchor ends the path in the result,
so a path can end at a CA-issued peer certificate (anchor kind
@racket['leaf]) or at an intermediate CA certificate (anchor kind
@racket['intermediate]), while @racket[ssl-peer-verified?] and
@racket[ssl-set-verify!] accept a path only when it ends at a
self-signed anchor or at one whose trust settings name the purpose, as
libssl does. Hostname checks are not part of the
result; see @racket[ssl-peer-check-hostname].

The trust anchors of the result are the certificates loaded into the
context that its trust settings do not reject for the purpose (see
@racket[ssl-load-verify-root-certificates!] and
@racket[ssl-load-distrusted-certificates!]). A certificate on the path
that the trust settings reject is a problem of the result, with check
@racket['trust-settings]. When the context uses the system's trust
evaluation (see @racket[ssl-load-verify-source!]) and the loaded
certificates do not complete the path, the system is asked, and if it
trusts the chain, the root of the chain that the system built serves as
the anchor and the system's intermediate certificates are added to the
presented ones.

On a server whose handshake is not staged, a certificate that the client
presents must verify (see @racket[ssl-try-verify!]), so a result is
available only for a client whose certificate verified. On a resumed
session the result is the one of the handshake that last authenticated
the same chain on the context---normally the original handshake---
including the time it was checked at, as long as the context still keeps
it: a context keeps the results of a bounded number of chains, and a
resumed session whose result is gone gets one for the same chain as of
the resumed handshake. The result is computed when it is first asked
for.

@history[#:added "9.3.14"
         #:changed "9.3.23" @elem{Trust settings and the system's trust
         evaluation take part in the result; a resumed session's result
         comes from the context instead of the session.}]}

@defproc[(ssl-set-verify-hostname! [ctx (or/c ssl-client-context? ssl-server-context?)]
                                   [on? any/c])
         void?]{

Requires hostname verification of SSL peers of connections made using
@racket[ctx] when @racket[on?] is @racket[#t]. When hostname
verification is enabled, the hostname associated with a connection
(see @racket[ssl-connect] or @racket[ports->ssl-ports]) is checked
against the hostnames listed in the peer's certificate. If the peer
certificate does not contain an entry matching the hostname, or if the
peer does not present a certificate, the connection is rejected and an
exception is raised. A hostname that is an IP address literal is matched
against the certificate's @tt{iPAddress} alternative names.

Hostname verification does not imply certificate verification. To
verify the certificate itself, also call @racket[ssl-set-verify!].
}

@defproc[(ssl-set-peer-limits! [cl (or/c ssl-client-context? ssl-server-context? ssl-listener?)]
                               [#:path-signature-checks path-signature-checks
                                (or/c exact-nonnegative-integer? +inf.0)
                                @#,elem{unchanged}]
                               [#:path-steps path-steps
                                (or/c exact-nonnegative-integer? +inf.0)
                                @#,elem{unchanged}]
                               [#:client-auth-requests client-auth-requests
                                (or/c exact-nonnegative-integer? +inf.0)
                                @#,elem{unchanged}]
                               [#:handshake-message-bytes handshake-message-bytes
                                (or/c exact-positive-integer? +inf.0)
                                @#,elem{unchanged}])
         void?]{

Bounds the work and the memory that a peer of a connection made with
@racket[cl] can cause. A limit that is not given keeps its value;
@racket[+inf.0] stands for no limit.

@itemlist[

@item{@racket[path-signature-checks], initially @racket[64], and
@racket[path-steps], initially @racket[5000], bound the search for a
certification path from the peer's certificate to a trust anchor: the
signatures verified, and the certificates looked at as a possible issuer
plus the certificates the search goes on from. The second is needed
because a few certificates that all issued each other can be put in an
exponential number of orders. A chain that needs more is rejected as
too complex. Ordinary chains, cross-signed ones included, take fewer
than 20 steps.}

@item{@racket[client-auth-requests], initially @racket[100], applies to
a client that has a certificate and a private key: it is the number of
times, on one connection, that the client signs in answer to the
server's requests for its certificate after the handshake (on TLS 1.2,
the renegotiations with such a request). A further request ends the
connection with a fatal alert.}

@item{@racket[handshake-message-bytes], initially @racket[131072], is the
length of the longest handshake message accepted. The connection holds
the messages of a handshake, and the bytes of an incomplete message,
before the peer has authenticated. A handshake accepts each kind of
message at most once, so the whole stays within a few times this limit.
A longer message ends the connection with a fatal alert when its header arrives. The longest
messages in practice are certificate chains.}

]

@history[#:added "9.3.42"]}

@defproc[(ssl-set-revocation-check! [ctx ssl-client-context?] [on? any/c])
         void?]{

Asks servers for a stapled OCSP response (the @tt{status_request}
extension) on connections made with @racket[ctx] when @racket[on?] is
true, and rejects a connection whose stapled response says the
server's certificate is revoked. A missing or unparsable response does
not fail the connection; only a response that verifies and reports
revocation does. No other revocation mechanism (CRL, live OCSP query)
is used.

@history[#:added "9.3.9"]}

@defproc[(ssl-set-ocsp-staple! [ctx ssl-server-context?] [response bytes?])
         void?]{

Makes servers using @racket[ctx] send @racket[response], a DER-encoded
OCSP response for the server's certificate, to clients that ask for
one (see @racket[ssl-set-revocation-check!]).

@history[#:added "9.3.9"]}

@defproc[(ssl-peer-certificate-hostnames [p ssl-port?])
         (listof string?)]{

Returns the list of hostnames for which the certificate of
@racket[p]'s peer is valid according to
@hyperlink["http://www.ietf.org/rfc/rfc2818.txt"]{RFC 2818}. If the
peer has not presented a certificate, @racket['()] is returned.

The result list may contain both hostnames such as
@racket["www.racket-lang.org"] and hostname patterns such as
@racket["*.racket-lang.org"].
}

@defproc[(ssl-peer-check-hostname [p ssl-port?] [hostname string?])
         boolean?]{

Returns @racket[#t] if the peer certificate of @racket[p] is valid for
@racket[hostname] according to
@hyperlink["http://www.ietf.org/rfc/rfc2818.txt"]{RFC 2818}.
}

@defproc[(ssl-key-update! [p ssl-port?]) void?]{

On a TLS 1.3 connection, rotates the traffic keys of the connection
represented by @racket[p] in both directions: a @tt{KeyUpdate} with
@tt{update_requested} is sent, so the peer updates its keys too. On a
TLS 1.2 connection this has no effect.

@history[#:added "9.3.9"]}

@defproc[(ssl-peer-subject-name [p ssl-port?]) (or/c bytes? #f)]{

If @racket[ssl-peer-verified?] would return @racket[#t] for
@racket[p], the result is a byte string for the subject field of
the certificate presented by the SSL port's peer, otherwise the result
is @racket[#f].

Use @racket[ssl-peer-check-hostname] or
@racket[ssl-peer-certificate-hostnames] instead to check the validity
of an SSL connection.
}

@defproc[(ssl-peer-issuer-name [p ssl-port?]) (or/c bytes? #f)]{

If @racket[ssl-peer-verified?] would return @racket[#t] for
@racket[p], the result is a byte string for the issuer field of
the certificate presented by the SSL port's peer, otherwise the result
is @racket[#f].}

@defproc[(ssl-default-channel-binding [p ssl-port?])
         (list/c symbol? bytes?)]{

Returns the default channel binding type and value for @racket[p], based on the
connection's TLS protocol version. Following
@hyperlink["https://datatracker.ietf.org/doc/html/rfc9266#section-3"]{RFC 9266 Section 3},
the result uses @racket['tls-exporter] for TLS 1.3 and later;
it uses @racket['tls-unique] for TLS 1.2 and earlier.

@history[#:added "8.6.0.4"]}

@defproc[(ssl-channel-binding [p ssl-port?]
                              [type (or/c 'tls-exporter
                                          'tls-unique
                                          'tls-server-end-point)])
         bytes?]{

Returns channel binding information for the TLS connection of
@racket[p]. An authentication protocol run over TLS can incorporate
information identifying the TLS connection (@racket['tls-exporter] or
@racket['tls-unique]) or
server certificate (@racket['tls-server-end-point]) into the
authentication process, thus preventing the authentication steps from
being replayed on another channel. Channel binding is described in
general in @hyperlink["https://tools.ietf.org/html/rfc5056"]{RFC 5056};
channel binding for TLS is described in
@hyperlink["https://tools.ietf.org/html/rfc5929"]{RFC 5929} and
@hyperlink["https://datatracker.ietf.org/doc/html/rfc9266"]{RFC 9266}.

The @racket['tls-exporter] type is available on TLS 1.3 connections
only. On a TLS 1.2 connection an exception is raised:
@hyperlink["https://datatracker.ietf.org/doc/html/rfc9266#section-4.2"]{RFC 9266 Section 4.2}
does not define the type for a connection on which renegotiation is
enabled, and a TLS 1.2 connection of this library can always renegotiate
(a client answers a server's @tt{HelloRequest}, and a server
renegotiates for @racket[ssl-set-verify!]), after which the exporter's
value is a different one. Use @racket['tls-unique] on TLS 1.2, as
@racket[ssl-default-channel-binding] does. (Racket's OpenSSL-based
implementation of this library returns a value for
@racket['tls-exporter] on TLS 1.2.)

If the channel binding cannot be retrieved (for example, if the
connection is closed), an exception is raised.

@history[
#:added "7.7.0.9"
#:changed "8.6.0.4" @elem{Added @racket['tls-exporter]. An exception is raised
for @racket['tls-unique] with a TLS 1.3 connection.}
]}


@defproc[(ssl-get-alpn-selected [p ssl-port?])
         (or/c bytes? #f)]{

Returns the ALPN protocol selected during negotiation, or @racket[#f]
if no protocol was selected.

If a server does not support any of the protocols proposed by a
client, it might reject the connection or it might accept the
connection without selecting an application protocol. So it is
recommended to always check the selected protocol after making a
connection.

@history[#:added "8.0.0.13"]}

@; ----------------------------------------------------------------------

@section[#:tag "x509-results"]{Certificate Paths and EC Private Keys}

@defmodule[openssl/x509]

The functions in this section carry out an operation and return what
they found; they do not decide whether the result is acceptable. A
certification path that does not reach a trust anchor, or a private key
whose bytes name no curve, is a result, not an error: the caller reads
the result and decides. An exception is raised only when the operation
itself cannot be carried out, such as for bytes that do not parse.

The @racketmodname[openssl/x509] module also provides functions for
reading and creating certificates that are not described here.

@defproc[(validate-certificate-path
          [chain (non-empty-listof (or/c bytes? certificate?))]
          [anchors (listof (or/c bytes? certificate?))]
          [#:purpose purpose (or/c 'server 'client #f) #f]
          [#:time time exact-integer? (current-seconds)]
          [#:path-signature-checks path-signature-checks
                                   (or/c exact-nonnegative-integer? +inf.0) 64])
         path-result?]{

Builds a certification path from the first certificate of
@racket[chain] (the end entity; the others may be in any order and may
include unused certificates) to one of @racket[anchors], and applies the
RFC 5280 checks that libssl applies for TLS peers to every certificate
on it: validity period at @racket[time] (in seconds), unknown critical
extensions, @tt{extendedKeyUsage} and the end entity's @tt{keyUsage}
for @racket[purpose] (not evaluated when @racket[purpose] is
@racket[#f]), and for each issuing certificate the CA flag and
@tt{keyCertSign}, path length constraints and name constraints.
Certificates are given as DER byte strings or as values from
@racket[read-certificate].

At each step a certificate from @racket[anchors] is preferred to one
from @racket[chain] as the issuer. Any certificate in @racket[anchors]
ends the path where it is reached, including the end entity itself; the
result reports what kind of certificate that anchor is. A certificate
in @racket[chain] (after the first) or in @racket[anchors] that does not
parse is left out and listed in the result. When more than
@racket[path-signature-checks] signatures would have to be verified to
find the issuers, the path ends there and the result has a problem for
the path as a whole.

Raises @racket[exn:fail] only if the first certificate of @racket[chain]
does not parse.

@history[#:added "9.3.14"
         #:changed "9.3.42" @elem{Added the @racket[#:path-signature-checks] argument.}]}

@deftogether[(
@defproc[(path-result? [v any/c]) boolean?]
@defproc[(path-result-entries [r path-result?]) (listof path-entry?)]
@defproc[(path-result-anchor [r path-result?]) (or/c path-anchor? #f)]
@defproc[(path-result-problems [r path-result?]) (listof path-problem?)]
@defproc[(path-result-unparsable [r path-result?]) (listof (cons/c (or/c 'presented 'anchor) bytes?))]
@defproc[(path-result-time [r path-result?]) exact-integer?]
@defproc[(path-result-valid? [r path-result?]) boolean?]
)]{

The result of @racket[validate-certificate-path].
@racket[path-result-entries] is the path, end entity first; if
@racket[path-result-anchor] is not @racket[#f], the last entry is the
anchor. @racket[path-result-problems] lists every failed check in the
order the checks were made, starting with a problem for the path as a
whole when it does not reach an anchor. @racket[path-result-unparsable]
lists the inputs that did not parse. @racket[path-result-time] is the
time the validity periods were checked at. @racket[path-result-valid?]
returns @racket[#t] when the path reaches an anchor and there are no
problems.

@history[#:added "9.3.14"]}

@deftogether[(
@defproc[(path-entry? [v any/c]) boolean?]
@defproc[(path-entry-der [e path-entry?]) bytes?]
@defproc[(path-entry-role [e path-entry?]) (or/c 'leaf 'intermediate 'anchor)]
@defproc[(path-entry-signature [e path-entry?]) (or/c 'valid 'not-checked 'no-issuer 'invalid 'unsupported)]
@defproc[(path-entry-rejected-issuers [e path-entry?]) (listof (cons/c bytes? (or/c 'invalid 'unsupported)))]
@defproc[(path-entry-not-before [e path-entry?]) string?]
@defproc[(path-entry-not-after [e path-entry?]) string?]
@defproc[(path-entry-validity [e path-entry?]) (or/c 'valid 'not-yet-valid 'expired 'unknown)]
@defproc[(path-entry-findings [e path-entry?]) (listof path-finding?)]
)]{

One certificate on a path. The role of an end entity that is itself the
anchor is @racket['leaf].

@racket[path-entry-signature] is the outcome of checking the
certificate's signature with the public key of the next entry, so only
the last entry of a path has an outcome other than @racket['valid]. When
the path reaches an anchor, the last entry is the anchor, whose own
signature is @racket['not-checked]. The last entry of a path that
reaches no anchor has one of these outcomes:

@itemlist[

@item{@racket['no-issuer]: no certificate names this one's issuer.}

@item{@racket['invalid] or @racket['unsupported]: certificates name the
issuer, but their keys do not verify the signature, or use a signature
or key algorithm that is not implemented.}

@item{@racket['not-checked]: a limit ended the path before the issuer was
found. The limit is either the path length of 10 certificates or, since
version 9.3.42, the @racket[#:path-signature-checks] argument of
@racket[validate-certificate-path].}

]

A last entry with @racket['not-checked] is therefore the anchor only if
@racket[path-result-anchor] is not @racket[#f].
@racket[path-result-problems] tells the two limits apart.

@racket[path-entry-rejected-issuers] lists the
certificates that were tried as the issuer and did not verify the
signature, with the outcome for each.

@racket[path-entry-not-before] and @racket[path-entry-not-after] are
the validity period as encoded; @racket[path-entry-validity] is the
outcome of comparing it with the result's time, or @racket['unknown]
when a time in the certificate is not in a recognized form.

@history[#:added "9.3.14"]}

@deftogether[(
@defproc[(path-anchor? [v any/c]) boolean?]
@defproc[(path-anchor-index [a path-anchor?]) exact-nonnegative-integer?]
@defproc[(path-anchor-kind [a path-anchor?]) (or/c 'leaf 'root 'intermediate)]
@defproc[(path-anchor-self-signed? [a path-anchor?]) boolean?]
)]{

The anchor that a path ends at: its index in the path, and its kind:
@racket['leaf] when the end entity itself is one of the anchors,
@racket['root] for a self-signed certificate, and
@racket['intermediate] for a certificate that is not self-signed, which
makes the path a partial chain. A certificate is self-signed as libssl
decides it: its subject equals its issuer, its authority key identifier
(if any) matches the certificate itself, and its signature algorithm
belongs to its key's algorithm; the signature itself is not checked.

@history[#:added "9.3.14"]}

@deftogether[(
@defproc[(path-finding? [v any/c]) boolean?]
@defproc[(path-finding-check [f path-finding?])
         (or/c 'validity 'critical-extensions 'extended-key-usage 'key-usage
               'ca 'path-length 'name-constraints)]
@defproc[(path-finding-outcome [f path-finding?]) (or/c 'pass 'fail 'absent 'not-evaluated)]
@defproc[(path-finding-message [f path-finding?]) (or/c string? #f)]
@defproc[(path-problem? [v any/c]) boolean?]
@defproc[(path-problem-index [p path-problem?]) (or/c exact-nonnegative-integer? #f)]
@defproc[(path-problem-check [p path-problem?]) symbol?]
@defproc[(path-problem-message [p path-problem?]) string?]
)]{

A check made on one certificate of a path, and a failed check. The
outcome @racket['absent] means that the certificate does not carry the
extension that the check reads, so the check imposes nothing;
@racket['not-evaluated] means that no purpose was given. The message
says why a check failed and is @racket[#f] otherwise. A problem with
index @racket[#f] and check @racket['path] concerns the path as a whole:
no anchor was reached, or the path exceeded the length limit. A problem
with check @racket['trust-settings] is reported only by
@racket[ssl-peer-verify-result], for a certificate that the context's
trust settings reject.

@history[#:added "9.3.14"]}

@defproc[(read-ec-private-key [src (or/c bytes? path-string?)]
                              [#:password password (or/c string? bytes? #f) #f])
         ec-private-key-info?]{

Reads an EC private key from @racket[src], given as bytes or as a file:
PEM (@tt{EC PRIVATE KEY}, @tt{PRIVATE KEY}, or @tt{ENCRYPTED PRIVATE KEY}
with @racket[password], PKCS#8 with PBES2) or DER (SEC1 or PKCS#8), and
reports what the key's bytes say, without supplying anything the bytes
do not contain. A curve given by explicit parameters is identified when
the parameters are exactly those of P-256, P-384 or P-521; a compressed
base point is decompressed for the comparison.

Raises @racket[exn:fail] if the bytes do not parse or are not an EC
private key, if explicit parameters describe a curve other than P-256,
P-384 or P-521, or if the PKCS#8 algorithm identifier and the SEC1
parameters name different curves.

@history[#:added "9.3.14"]}

@deftogether[(
@defproc[(ec-private-key-info? [v any/c]) boolean?]
@defproc[(ec-private-key-info-curve [k ec-private-key-info?]) (or/c 'p256 'p384 'p521 string? 'unknown)]
@defproc[(ec-private-key-info-curve-source [k ec-private-key-info?]) (or/c 'oid 'explicit 'implicit 'none)]
@defproc[(ec-private-key-info-scalar [k ec-private-key-info?]) bytes?]
@defproc[(ec-private-key-info-public-key [k ec-private-key-info?]) (or/c bytes? #f)]
)]{

What an EC private key's bytes say. The curve is @racket['p256],
@racket['p384] or @racket['p521]; the dotted object identifier of a named
curve that is not implemented; or @racket['unknown] when the bytes name
no curve. The curve source says where the curve came from: a named
curve (@racket['oid]), explicit parameters (@racket['explicit]), NULL
@tt{implicitlyCA} parameters, which name no curve (@racket['implicit]),
or no parameters at all (@racket['none]). The scalar is the private key
octets as encoded, and the public key is the point octets of the
optional SEC1 public key field, or @racket[#f] when it is absent.

@racket[ssl-load-private-key!] loads a key that names no curve only
when it is a bare SEC1 key with a 32-octet private key and a public key
that is the P-256 point of the private key; it rejects a key with
neither parameters nor a public key, such as this library's earlier key
writer produced. This function reads both and reports the curve as
@racket['unknown].

@history[#:added "9.3.14"]}
@; ----------------------------------------------------------------------

@section[#:tag "staged"]{Staged Handshakes}

A staged handshake stops when the peer's identity is settled---its
certificate chain has arrived and it has proven possession of the leaf
certificate's private key (with @tt{CertificateVerify} or the signed
@tt{ServerKeyExchange}, or on a resumed session with its @tt{Finished}
message)---and returns control to the caller. The caller inspects the
chain, decides, and then continues the handshake with
@racket[ssl-staged-continue!] or ends it with @racket[ssl-staged-abort!].

During a staged handshake the library makes no trust decision of its
own: the verification settings of the context
(@racket[ssl-set-verify!], @racket[ssl-try-verify!],
@racket[ssl-set-verify-hostname!], @racket[ssl-set-revocation-check!])
are not applied, and @racket[ssl-peer-verified?] reports the caller's
decision. The checks that prove the peer holds the key of the
certificate it presented always run, before the decision point; their
failure ends the handshake. The @racketidfont{ssl-staged-...} queries
compute the library's checks on request, as advice;
@racket[ssl-staged-recommendation] is exactly what a handshake that is
not staged would decide with the same context.

A server that wants client certificates still asks for them through its
context (@racket[ssl-set-verify!] or @racket[ssl-try-verify!]); on a
staged handshake, the decision point is reached whether or not the
client sent one.

Sessions of staged handshakes are kept apart from the others': a staged
client neither offers nor caches a resumable session, and a staged server
issues session tickets that only staged handshakes on the same context
can resume. A decision the caller made is thus never inherited by a
handshake the library decides, nor the other way round
(@racket[ssl-staged-resumed?] tells a staged server that a session is
being resumed).

A staged handshake must be continued or aborted; until then, the peer
waits. Identity decisions that come up later on the connection are made
by the library: a TLS 1.2 server that renegotiates must present the same
chain the caller accepted, or the connection fails, and the caller's
decision then stands for the renegotiated connection; a server's own
request for a client certificate on an established connection
(@racket[ssl-set-verify!] on a port) is verified with the context's
settings. A caller that wants to decide those as well drives the
@racketmodname[openssl/tls-machine] directly (see @secref["tls-machine"]).

@defproc[(ports->ssl-ports/staged
           [input-port input-port?]
           [output-port output-port?]
           [#:mode mode (or/c 'connect 'accept) 'connect]
           [#:context context (or/c ssl-client-context? ssl-server-context?)
                      ((if (eq? mode 'accept)
                           ssl-make-server-context
                           ssl-make-client-context)
                       protocol)]
           [#:encrypt protocol ssl-protocol-symbol/c 'auto]
           [#:close-original? close-original? boolean? #f]
           [#:shutdown-on-close? shutdown-on-close? boolean? #f]
           [#:error/ssl error procedure? error]
           [#:hostname hostname (or/c string? #f) #f]
           [#:alpn alpn-protos (listof bytes?) null])
         ssl-staged?]{

Like @racket[ports->ssl-ports], but returns a staged handshake once the
decision point is reached. A failure before that point raises an
exception, as with @racket[ports->ssl-ports].}

@defproc[(ssl-connect/staged [hostname string?]
                             [port-no (integer-in 1 (sub1 (expt 2 16)))]
                             [client-protocol (or/c ssl-client-context? ssl-protocol-symbol/c) 'auto]
                             [#:alpn alpn-protos (listof bytes?) null])
         ssl-staged?]{

Like @racket[ssl-connect], but staged: connects to @racket[hostname]
and returns at the decision point.}

@defproc[(ssl-accept/staged [listener ssl-listener?]) ssl-staged?]{

Like @racket[ssl-accept], but staged.}

@defproc[(ssl-staged? [v any/c]) boolean?]{

Returns @racket[#t] if @racket[v] is a staged handshake.}

@defproc[(ssl-staged-continue! [staged ssl-staged?]
                               [#:verified? verified? any/c #t])
         (values input-port? output-port?)]{

Finishes the handshake and returns the connection's ports;
@racket[ssl-peer-verified?] reports @racket[verified?] for them. A
failure while finishing raises an exception as @racket[ports->ssl-ports]
would, after closing the original ports when they are to be closed.}

@defproc[(ssl-staged-abort! [staged ssl-staged?]
                            [alert (or/c 'handshake-failure 'bad-certificate
                                         'unsupported-certificate 'certificate-revoked
                                         'certificate-expired 'certificate-unknown
                                         'unknown-ca 'access-denied
                                         'certificate-required)
                                   'bad-certificate]
                            [message string? "rejected by the application"])
         void?]{

Sends a fatal @racket[alert] to the peer and ends the handshake. When
the original ports are to be closed (with @racket[ssl-connect/staged],
@racket[ssl-accept/staged], or @racket[#:close-original? #t]), they are
closed. @racket['certificate-required] is a TLS 1.3 alert.

A staged handshake is continued or aborted at most once; a second call
of either procedure raises an exception.}

@deftogether[(
@defproc[(ssl-staged-role [staged ssl-staged?]) (or/c 'client 'server)]
@defproc[(ssl-staged-context [staged ssl-staged?]) ssl-context?]
@defproc[(ssl-staged-peer-certificates [staged ssl-staged?]) (listof bytes?)]
@defproc[(ssl-staged-resumed? [staged ssl-staged?]) boolean?]
@defproc[(ssl-staged-protocol-version [staged ssl-staged?]) (or/c 'tls13 'tls12)]
@defproc[(ssl-staged-hostname [staged ssl-staged?]) (or/c string? #f)]
@defproc[(ssl-staged-ocsp-response [staged ssl-staged?]) (or/c bytes? #f)]
)]{

What the decision is about: our role in the handshake; the context it
uses; the peer's certificate chain as presented, DER-encoded, leaf
first---on a resumed session, the chain of the original handshake, and
for a server, @racket[null] when the client sent no certificate; whether
the session is resumed; the protocol version; for a client the host name
it connects to and for a server the name the client asked for (SNI), or
@racket[#f]; and an OCSP response the server stapled (DER), or
@racket[#f].}

@defproc[(ssl-staged-certificate-paths [staged ssl-staged?]
                                       [#:trust trust ssl-context? (ssl-staged-context staged)]
                                       [#:limit limit exact-positive-integer? 16])
         (listof (listof bytes?))]{

Returns the certification paths from the peer's leaf certificate to the
roots loaded into @racket[trust], each a list of DER-encoded
certificates, leaf first and root last, at most @racket[limit] of them.
The first path is the one a non-staged handshake would validate. When
@racket[trust] uses the system's trust evaluation (see
@racket[ssl-load-verify-source!]) and the system trusts the chain, the
path the system built comes last. A path
may go through a certificate that @racket[trust] distrusts (see
@racket[ssl-load-distrusted-certificates!]); @racket[ssl-staged-path-findings]
reports it. The search is bounded by the limits of @racket[trust] (see
@racket[ssl-set-peer-limits!]), so a peer that presents many certificates
with the same name may get fewer paths.}

@defproc[(ssl-staged-path-findings [staged ssl-staged?]
                                   [path (non-empty-listof bytes?)]
                                   [#:trust trust ssl-context? (ssl-staged-context staged)])
         (listof ssl-finding?)]{

Applies the library's checks for the peer's purpose (server or client
authentication) to every certificate of @racket[path] and returns every
problem found, or @racket[null] when there is none: validity period,
unsupported critical extensions, extended key usage, key usage, CA
status, path length and name constraints, and distrust by
@racket[trust]. The certificate signatures along @racket[path] are
checked when it is built by @racket[ssl-staged-certificate-paths].}

@defproc[(ssl-staged-hostname-findings [staged ssl-staged?]
                                       [hostname (or/c string? #f) (ssl-staged-hostname staged)])
         (listof ssl-finding?)]{

Returns @racket[null] if the peer's leaf certificate matches
@racket[hostname], as @racket[ssl-set-verify-hostname!] checks it, or a
list with one finding otherwise.}

@defproc[(ssl-staged-system-trust [staged ssl-staged?])
         (values boolean? (or/c (listof bytes?) string?))]{

Evaluates the peer's chain with the system's trust settings alone, as
the @racket[(list 'macosx-keychain #f)] verification source does: returns
@racket[#t] and the chain the system built (DER-encoded, leaf first,
ending with the trusted root), or @racket[#f] and the system's reason.
On platforms without a system trust evaluation, the result is
@racket[#f] and a message saying so.}

@defproc[(ssl-staged-recommendation [staged ssl-staged?])
         (values (or/c 'accept 'accept-unverified 'reject) (or/c string? #f))]{

Returns what a non-staged handshake with the same context would do:
@racket['accept] (continue, verified), @racket['accept-unverified]
(continue, @racket[ssl-peer-verified?] returns @racket[#f]), or
@racket['reject], and for the latter two the reason.}

@deftogether[(
@defproc[(ssl-finding? [v any/c]) boolean?]
@defproc[(ssl-finding-code [finding ssl-finding?]) symbol?]
@defproc[(ssl-finding-index [finding ssl-finding?]) exact-nonnegative-integer?]
@defproc[(ssl-finding-message [finding ssl-finding?]) string?]
)]{

A problem found by a staged query: a symbol naming the check
(@racket['not-yet-valid], @racket['expired], @racket['validity-unknown]
for a validity period in an unrecognized form, @racket['critical-extension],
@racket['extended-key-usage], @racket['key-usage], @racket['not-ca],
@racket['issuer-key-usage], @racket['path-length],
@racket['name-constraints], @racket['rejected], @racket['hostname],
@racket['no-certificate]), the position of the certificate in the path
(@racket[0] for the leaf), and a message.}

@history[#:added "9.3.23"]

@; ----------------------------------------------------------------------

@section[#:tag "tls-machine"]{The TLS Machine}

@defmodule[openssl/tls-machine]

The @racketmodname[openssl/tls-machine] library is the TLS implementation
underneath @racketmodname[openssl], without the ports: a @deftech{TLS
machine} is an immutable value that holds the state of one connection,
and @racket[tls-step] takes a machine and one input---bytes received from
the transport, a decision about the peer, application data to send, or a
control request---and returns the next machine, the bytes to send to the
transport, and the events that happened. It performs no I/O, creates no
threads, and makes no trust decision: when the peer's certificate chain
has arrived and the peer has proven possession of its key, the machine
reports a @racket[tls-peer-identity] event and waits for the caller's
@racket[tls-accept] or @racket[tls-reject]. Two machines can be connected
in memory by handing each one's output to the other.

Protocol failures do not raise exceptions: the machine sends a fatal
alert, reports a @racket[tls-fatal] event and closes. An exception is
raised only for an input the machine cannot take: a decision when none
is pending, data to send on a closed write direction, a client
authentication request on a client, on a TLS 1.3 connection whose client
did not offer post-handshake authentication, or while a previous request
is still in progress.

@defproc[(make-tls-config [#:versions versions (listof (or/c 'tls13 'tls12)) '(tls13 tls12)]
                          [#:server-name server-name (or/c string? #f) #f]
                          [#:alpn alpn (listof bytes?) null]
                          [#:alpn-required? alpn-required? any/c #f]
                          [#:identity identity (or/c (cons/c (listof bytes?) any/c) #f) #f]
                          [#:sni-select sni-select (or/c (-> string? (or/c (cons/c (listof bytes?) any/c) #f)) #f) #f]
                          [#:session session (or/c tls-session13? tls-session12? #f) #f]
                          [#:ticket-key ticket-key (or/c bytes? #f) #f]
                          [#:ocsp-request? ocsp-request? any/c #f]
                          [#:ocsp-staple ocsp-staple (or/c bytes? #f) #f]
                          [#:client-cert client-cert (or/c #f 'request 'require) #f]
                          [#:client-ca-names client-ca-names (listof bytes?) null]
                          [#:client-auth-limit client-auth-limit (or/c exact-nonnegative-integer? +inf.0) 100]
                          [#:handshake-limit handshake-limit (or/c exact-positive-integer? +inf.0) 131072]
                          [#:keylog? keylog? any/c #f]
                          [#:random-bytes random-bytes (-> exact-nonnegative-integer? bytes?) @#,elem{the system random source}]
                          [#:now now (-> real?) current-inexact-milliseconds]
                          [#:sign sign (-> any/c exact-nonnegative-integer? bytes? bytes?) @#,elem{the built-in signer}]
                          [#:dh-generate dh-generate (-> any/c (values bytes? bytes?)) @#,elem{the built-in generator}]
                          [#:suites13 suites13 (listof exact-nonnegative-integer?) @#,elem{all TLS 1.3 suites}]
                          [#:suites12 suites12 (listof exact-nonnegative-integer?) @#,elem{all TLS 1.2 suites}]
                          [#:groups groups (listof exact-nonnegative-integer?) @#,elem{X25519, P-256, P-384, P-521}]
                          [#:sig-schemes sig-schemes (listof exact-nonnegative-integer?) @#,elem{all supported schemes}])
         tls-config?]{

Creates the configuration of a machine. @racket[versions] are the
protocol versions to negotiate, in preference order. @racket[server-name]
is, for a client, the name used for SNI and session lookup.
@racket[identity] is our certificate chain (DER, leaf first) and private
key, the latter as @racket[ssl-load-private-key!] parses it; a server
needs one, or an @racket[sni-select] procedure that maps the name a
client asks for to an identity. @racket[session] is, for a client, a
session received in an earlier @racket[tls-session-ticket] event to
resume; @racket[ticket-key] is, for a server, the 32-byte key under which
it issues self-contained session tickets, or @racket[#f] to issue none.
@racket[client-cert] makes a server request or require a client
certificate, naming the @racket[client-ca-names] (DER names) it accepts.
@racket[client-auth-limit] is, for a client with an identity, the number
of times it signs in answer to the server's requests for its certificate
on the open connection (on TLS 1.2, in renegotiations); one more request
is a protocol failure, and so is a handshake message of more than
@racket[handshake-limit] bytes.
Cipher suites, groups and signature schemes are the IANA code points, in
preference order.

Everything the handshake draws at random comes from
@racket[random-bytes]; the time from @racket[now]; signatures with our
private key from @racket[sign], which is given the key, the signature
scheme and the content; and finite-field Diffie-Hellman key pairs from
@racket[dh-generate], given the prime. Replacing them makes a handshake
reproducible (the signature algorithms themselves draw their own
randomness inside @racket[sign], so a reproducible signer caches by
content).}

@defproc[(tls-config? [v any/c]) boolean?]{Returns @racket[#t] if @racket[v] is a configuration.}

@deftogether[(
@defproc[(make-tls-client [config tls-config?]) tls-machine?]
@defproc[(make-tls-server [config tls-config?]) tls-machine?]
@defproc[(tls-machine? [v any/c]) boolean?]
)]{

Creates a client or server machine in its @racket['start] phase. A client
produces its first flight on its first step (see @racket[tls-start]); a
server waits for the client's.}

@defproc[(tls-step [machine tls-machine?] [input tls-input?])
         (values tls-machine? bytes? (listof tls-event?))]{

Applies @racket[input] to @racket[machine] and returns the next machine,
the bytes to write to the transport (possibly empty), and the events that
happened, in order. One step processes everything the input allows: a
whole flight of handshake messages, several records of application data.
After a @racket[tls-peer-identity] event the machine stops consuming
input until it receives a @racket[tls-input-decide]. The old machine
value stays valid.

The inputs are:

@itemlist[

@item{@racket[(tls-input-bytes _bs)]: bytes received from the transport,
in any amount, including none (which only lets a machine in its
@racket['start] phase produce its first flight).}

@item{@racket[(tls-input-decide _decision)]: the answer to a pending
@racket[tls-peer-identity] event, a @racket[tls-accept] or a
@racket[tls-reject]. Raises @racket[exn:fail:contract] when no decision
is pending.}

@item{@racket[(tls-input-send _bs)]: application data to send. Before the
handshake is over it is queued and sent when the connection opens; after
the write direction is closed, or on a closed connection, it raises
@racket[exn:fail:contract].}

@item{@racket[(tls-input-close)]: sends @tt{close_notify} and closes the
write direction.}

@item{@racket[(tls-input-key-update _request-peer?)]: TLS 1.3, on an open
connection: rotates our keys and, when @racket[_request-peer?] is true,
asks the peer to rotate too.}

@item{@racket[(tls-input-request-client-auth _require?)]: on an open server
connection, asks the client for its certificate: by post-handshake
authentication on TLS 1.3, by renegotiation on TLS 1.2 (RFC 5746). The
client's answer arrives later as a @racket[tls-peer-identity] event whose
@racket[when] is @racket['post-handshake] or @racket['renegotiation]; on
TLS 1.2 the renegotiation runs under the connection's keys, application
data keeps flowing, and a client that cannot renegotiate is reported with
a @racket[tls-renegotiation-declined] event.}

]}

@defproc[(tls-start [machine tls-machine?])
         (values tls-machine? bytes? (listof tls-event?))]{

The same as a step with no bytes: the first flight of a client.}

@deftogether[(
@defproc[(machine-phase [machine tls-machine?])
         (or/c 'start 'handshake 'awaiting-decision 'open 'closed)]
@defproc[(machine-state [machine tls-machine?]) symbol?]
@defproc[(machine-pending [machine tls-machine?]) (or/c tls-peer-identity? #f)]
)]{

Where the machine is: its phase; the name of its protocol state, for
reports and tests; and the identity awaiting a decision, when the phase
is @racket['awaiting-decision]. A TLS 1.2 renegotiation takes an open
machine back through @racket['handshake] and @racket['awaiting-decision]
to @racket['open].}

@deftogether[(
@defproc[(tls-input? [v any/c]) boolean?]
@defproc[(tls-input-bytes [bs bytes?]) tls-input?]
@defproc[(tls-input-decide [decision (or/c tls-accept? tls-reject?)]) tls-input?]
@defproc[(tls-input-send [bs bytes?]) tls-input?]
@defproc[(tls-input-close) tls-input?]
@defproc[(tls-input-key-update [request-peer? any/c]) tls-input?]
@defproc[(tls-input-request-client-auth [require? any/c]) tls-input?]
)]{

The inputs of @racket[tls-step]; each has a predicate as well
(@racket[tls-input-bytes?] and so on).}

@deftogether[(
@defproc[(tls-accept [verified? any/c]) tls-accept?]
@defproc[(tls-accept? [v any/c]) boolean?]
@defproc[(tls-accept-verified? [decision tls-accept?]) any/c]
@defproc[(tls-reject [alert (integer-in 0 255)] [message string?]) tls-reject?]
@defproc[(tls-reject? [v any/c]) boolean?]
@defproc[(tls-reject-alert [decision tls-reject?]) (integer-in 0 255)]
@defproc[(tls-reject-message [decision tls-reject?]) string?]
)]{

Decisions about a @racket[tls-peer-identity]: continue, recording
@racket[verified?] in the @racket[tls-established] event, or send the
fatal @racket[alert] (a TLS alert description) and close.}

@defproc[(tls-event? [v any/c]) boolean?]{Returns @racket[#t] for every event below.}

@defstruct*[tls-need-input ()]{The machine needs more bytes from the transport to go on.}

@defstruct*[tls-peer-identity ([role (or/c 'client 'server)]
                               [version (or/c 'tls13 'tls12)]
                               [peer-certs (listof bytes?)]
                               [resumed? boolean?]
                               [server-name (or/c string? #f)]
                               [ocsp-staple (or/c bytes? #f)]
                               [when (or/c 'handshake 'post-handshake 'renegotiation)])]{

The peer's chain has arrived (DER, leaf first; on a resumed session the
chain of the original handshake; @racket[null] when a client sent none)
and the peer has proven possession of its key. @racket[role] is ours;
@racket[server-name] is, for a client, the configured host name, and for
a server the name the client asked for; @racket[ocsp-staple] is the OCSP
response a server stapled. The machine waits for a
@racket[tls-input-decide].}

@defstruct*[tls-established ([version (or/c 'tls13 'tls12)]
                             [suite exact-nonnegative-integer?]
                             [alpn (or/c bytes? #f)]
                             [server-name (or/c string? #f)]
                             [resumed? boolean?]
                             [verified? any/c]
                             [peer-certs (listof bytes?)]
                             [binding tls-binding?])]{

The handshake is over and the connection is open; @racket[verified?] is
what the decision said. A TLS 1.2 renegotiation produces a new one.}

@defstruct*[tls-binding ([alg any/c] [exporter-master (or/c bytes? #f)]
                         [server-cert-der (or/c bytes? #f)] [tls-unique (or/c bytes? #f)]
                         [exporter (or/c (-> bytes? (or/c bytes? #f) exact-nonnegative-integer? bytes?) #f)])]{

Channel-binding material (RFC 5929, RFC 9266): the hash algorithm and
exporter master secret (TLS 1.3, for @tt{tls-exporter}), the server's
certificate (for @tt{tls-server-end-point}), the first
@tt{Finished} message (TLS 1.2, @tt{tls-unique}), and the RFC 5705
exporter of a TLS 1.2 connection that negotiated the Extended Master
Secret extension (@racket[#f] without the extension, and on TLS 1.3): a
procedure that takes a label, a context of at most 65535 bytes or
@racket[#f], and a length. The exporter's value belongs to one
handshake: a renegotiation produces a new @racket[tls-established]
whose exporter gives different values. For that reason RFC 9266 does
not define the @tt{tls-exporter} channel binding for a TLS 1.2
connection that can renegotiate, and @racket[ssl-channel-binding] does
not provide it; a caller of the machine that never feeds it
@racket[tls-input-request-client-auth] and treats a second
@racket[tls-established] as an error can use the procedure with the
label and zero-length context of RFC 9266.}

@deftogether[(
@defstruct*[tls-app-data ([bytes bytes?])]
@defstruct*[tls-session-ticket ([session (or/c tls-session13? tls-session12?)])]
@defstruct*[tls-key-updated ()]
@defstruct*[tls-peer-closed ()]
@defstruct*[tls-fatal ([alert (integer-in 0 255)] [message string?] [sent? boolean?])]
@defstruct*[tls-keylog ([line string?])]
@defstruct*[tls-renegotiation-declined ([reason (or/c 'peer-declined 'insecure-peer)])]
)]{

Application data received; a session a client may give to a later
configuration as @racket[#:session]; the peer rotated its keys (TLS
1.3); the peer sent @tt{close_notify}, ending the read direction; the
connection ended with a fatal alert that we sent (@racket[sent?]) or
received, and the machine is closed; a line in the NSS key log format
(when @racket[#:keylog?] is on); and a TLS 1.2 server's
@racket[tls-input-request-client-auth] could not renegotiate, because the
client answered with a @tt{no_renegotiation} warning or never negotiated
RFC 5746 secure renegotiation (the connection stays open).}

@deftogether[(
@defstruct*[tls-session13 ([suite exact-nonnegative-integer?] [psk bytes?] [ticket bytes?]
                           [issued-ms real?] [age-add exact-nonnegative-integer?]
                           [lifetime exact-nonnegative-integer?] [alpn (or/c bytes? #f)]
                           [server-name (or/c string? #f)] [peer-certs (listof bytes?)])]
@defstruct*[tls-session12 ([ticket bytes?] [master bytes?] [suite exact-nonnegative-integer?]
                           [ems? boolean?] [alpn (or/c bytes? #f)] [server-name (or/c string? #f)]
                           [peer-certs (listof bytes?)])]
)]{

Resumable sessions, as a @racket[tls-session-ticket] event hands them
out. They contain the session's secret and the chain that was
authenticated when it was established; a caller that resumes one decides
about that chain again at the new handshake's @racket[tls-peer-identity].}

@history[#:added "9.3.23"]

@; ----------------------------------------------------------------------

@section{SHA-1 Hashing}

@defmodule[openssl/sha1]{The @racketmodname[openssl/sha1] library
provides a Racket wrapper for the OpenSSL library's SHA-1 hashing
functions. If the OpenSSL library cannot be opened, this library logs
a warning and falls back to the implementation in
@racketmodname[file/sha1].}

@defproc[(sha1 [in input-port?]) string?]{

Returns a 40-character string that represents the SHA-1 hash (in
hexadecimal notation) of the content from @racket[in], consuming all
of the input from @racket[in] until an end-of-file.

The @racket[sha1] function composes @racket[bytes->hex-string] with
@racket[sha1-bytes].}

@defproc[(sha1-bytes [in input-port?]) bytes?]{

Returns a 20-byte byte string that represents the SHA-1 hash of the
content from @racket[in], consuming all of the input from @racket[in]
until an end-of-file.

The @racket:sha1-bytes function from @racketmodname[racket/base]
computes the same result and is only slightly slower.}

@defproc[(bytes->hex-string [bstr bytes?]) string?]{

Converts the given byte string to a string representation, where each
byte in @racket[bstr] is converted to its two-digit hexadecimal
representation in the resulting string.}

@defproc[(hex-string->bytes [str string?]) bytes?]{

The inverse of @racket[bytes->hex-string].}

@; ----------------------------------------------------------------------

@section{MD5 Hashing}

@defmodule[openssl/md5]{The @racketmodname[openssl/md5] library
provides a Racket wrapper for the OpenSSL library's MD5 hashing
functions. If the OpenSSL library cannot be opened, this library logs
a warning and falls back to the implementation in
@racketmodname[file/md5].}

@history[#:added "6.0.0.3"]

@defproc[(md5 [in input-port?]) string?]{

Returns a 32-character string that represents the MD5 hash (in
hexadecimal notation) of the content from @racket[in], consuming all
of the input from @racket[in] until an end-of-file.

The @racket[md5] function composes @racket[bytes->hex-string] with
@racket[md5-bytes].}

@defproc[(md5-bytes [in input-port?]) bytes?]{

Returns a 16-byte byte string that represents the MD5 hash of the
content from @racket[in], consuming all of the input from @racket[in]
until an end-of-file.}

@; ----------------------------------------------------------------------

@(define foreign-doc '(lib "scribblings/foreign/foreign.scrbl"))

@section[#:tag "libcrypto"]{The @filepath{libcrypto} Shared Library}

@defmodule[openssl/libcrypto]{The @racketmodname[openssl/libcrypto]
library provides a @tech[#:doc foreign-doc]{foreign-library value} for
the @filepath{libcrypto} shared library.}


@defthing[libcrypto (or/c #f ffi-lib?)]{

Returns a @tech[#:doc foreign-doc]{foreign-library value} for
@filepath{libcrypto}, or @racket[#f] if the library could not be found
or loaded. The load attempt uses the versions specified by
@racket[openssl-lib-versions].}

@defthing[libcrypto-load-fail-reason (or/c #f string?)]{

Either @racket[#f] when @racket[libcrypto] is non-@racket[#f], or a
string when @racket[libcrypto] is @racket[#f]. In the latter case, the
string provides an error message for the attempt to load
@filepath{libcrypto}.}


@defthing[openssl-lib-versions (listof string?)]{

A list of versions that are tried for loading @filepath{libcrypto}.
The list of version strings is suitable as a second argument to
@racket[ffi-lib].}

@; ----------------------------------------------------------------------

@section[#:tag "libssl"]{The @filepath{libssl} Shared Library}

@defmodule[openssl/libssl]{The @racketmodname[openssl/libssl]
library provides a @tech[#:doc foreign-doc]{foreign-library value} for
the @filepath{libssl} shared library.}


@defthing[libssl (or/c #f ffi-lib?)]{

Returns a @tech[#:doc foreign-doc]{foreign-library value} for
@filepath{libssl}, or @racket[#f] if the library could not be found
or loaded. The load attempt uses the versions specified by
@racket[openssl-lib-versions].}

@defthing[libssl-load-fail-reason (or/c #f string?)]{

Either @racket[#f] when @racket[libssl] is non-@racket[#f], or a
string when @racket[libssl] is @racket[#f]. In the latter case, the
string provides an error message for the attempt to load
@filepath{libssl}.}

@; ----------------------------------------------------------------------

@section[#:tag "legacy"]{Legacy Providers}

@defmodule[openssl/legacy]{The @racketmodname[openssl/legacy] library
does not provide any definitions, but when the module is instantiated,
it attempts to load OpenSSL legacy algorithms. It also creates a
dependency on a legacy-provider shared library, if one is installed
as part of the Racket installation, to be included with a stand-alone
executable distribution.}

@history[#:added "9.0.0.4"]
