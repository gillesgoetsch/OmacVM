# 0078: A Bridge command is one small program, not a job for the events service

Status: accepted, built (`bridge-commands`), always on.

## Context

`omacvm-bridge volume +5` ran bash, `ip`, awk, sort, od, tr, curl, jq, python3
and curl again: the way to the Mac, a proof that the Bridge at the other end
knows the token, then the request. Dragging a slider or turning the wheel on
the bar did all of it again for every step.

`omacvm-bridge-events` already holds a connection to the Bridge for the whole
session, so the first idea was to hand the commands to it over its socket.

## Decision

`omacvm-bridge` stays the bash script that knows the commands. It becomes
(`exec`) one C program, `omacvm-bridge-http`, that does the proof and the
request itself and then prints the answer. `guest/install.sh` builds it in the
VM with gcc, as it is done for `notchcast` and `omacvm-drop-at`. SHA-256 and
HMAC are `notchcast`'s, now in a header both include.

The rules for the token are the same: a fresh nonce and a fresh proof before
every request, the Mac's address in the proof, the token read from the user's
file and never on a command line. The Mac side does not change.

Measured on 31 December 2026 in an OmacVM test VM (Omarchy 4.6.3, 12 vCPUs) on
an Apple silicon Mac with other jobs running (load 9 to 15), against a stand-in for
the Bridge that answers at once. Old and new ran in turn, 100 times each for
`volume +5` and 24 times each for ten in a row. Median of each of the two rounds:

| | Before | After |
|---|---|---|
| `volume +5` | 17.4 and 17.6 ms | 1.8 and 2.0 ms |
| ten in a row | 176 and 180 ms | 19 and 20 ms |
| CPU time of `volume +5` | 20 ms | 1 ms |
| processes, one command | 20 | 1 |
| processes, ten in a row | 200 | 10 |

The readers of `omacvm-bridge events` use the program as well, on the session's
socket (`-s`). A pair of bash and socat for each reader became one process. With
the service's own stream that is 7 processes with 0.8 MB (PSS) where bash and
socat alone took 9.8 MB.

## Not chosen

- **Commands through `omacvm-bridge-events`.** Its open connection cannot take
  a request: the Bridge answers one request per connection and then streams, so
  the service would need a new proof and a new connection for each command too.
  The script would still have to start a program to talk to the socket. A
  command that depends on the service also needs a second way for when it hangs
  or is gone, so all of the old code would stay. And a request can take a while
  (a Wi-Fi scan 2 to 4 s, the password prompt up to a minute), which must not
  hold up the events.
- **One proof for several requests.** A proof says who listened a moment ago.
  On 127.0.0.1 another Mac program can take the port as soon as the Bridge
  quits, and would then get the token. The proof costs one round trip.
- **The bar's widgets on the socket themselves** (Quickshell's `Socket`). Each
  of them would need its own way to the Mac for when the socket is gone, which
  `omacvm-bridge events` has. What is left to save is one small sleeping
  process for each reader.
- **OpenSSL's libcrypto for the HMAC.** An OpenSSL update with a new library
  version would break the program until the next `omacvm apply`.
- **All of `omacvm-bridge` in C.** Starting bash is what is left of the time,
  but the commands and their checks are easier to read and change in the script.

## Consequences

- The VM needs gcc when OmacVM installs or updates the Bridge's side. It is in
  every VM's packages. If the build fails, the installer says so and leaves the
  client from before as it was.
- Up to 3.9.0 the time zone service ran the client in OmacVM's copy of `src/`,
  not the installed one. That copy is replaced before the program is built, and a
  repair of another feature doesn't build it at all. So the service now runs the
  installed client, and `guest/install.sh` replaces it before anything else.
- `omacvm-bridge` no longer follows `http_proxy`. The Mac is never behind a
  proxy for its own VM.
- `omacvm-bridge scan --cached` now fails with the exit code of every other
  command. It said 0 when the Bridge answered with an error.
- The answers, the exit codes (curl's) and the line on stderr for an error from
  the Bridge are as before.
