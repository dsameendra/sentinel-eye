# SPIKE-6 d18: bind / keep-alive / proxy-header / multi-socket experiments

uvicorn 0.53.0, h11 0.16, httptools 0.8.0, macOS (Darwin 27.3), same uid, loopback ports 21xxx. Scripts: `spike-d18/`. Raw log below (verbatim from `logs/spike-d18.log`; the first E1/E2 block is the original run, the APPENDIX is the re-run).

## Conclusions
- **E1**: uvicorn sets only SO_REUSEADDR. With A=0.0.0.0, B=127.0.0.1 (REUSEADDR) binds fine and wins connects to 127.0.0.1 (hijack). With A bound explicitly to 127.0.0.1 and LAN, B=127.0.0.1 is refused (EADDRINUSE) in every option set; B=0.0.0.0 with REUSEADDR is allowed but connects to 127.0.0.1 still go to A (the specific listener). Cross-uid not tested; BSD semantics predict refusal without SO_REUSEPORT on both. The LAN-IP data path cannot be exercised in this sandbox (plain socket control never accepts on the LAN IP either).
- **E2**: both h11 and httptools accept a WebSocket upgrade as the 2nd request on a keep-alive connection; scope client/server match the socket (same local port 55977/55978 in both dumps).
- **E3**: default proxy headers from 127.0.0.1 turn client into `["10.9.9.9",0]`; `--no-proxy-headers` keeps the real socket peer. Use `--no-proxy-headers`.
- **E4**: `uvicorn.Server(...).serve(sockets=[s1,s2])` serves both sockets (both LISTEN in lsof; loopback request OK). CLI `--fd` takes one int (uses AF_UNIX fromfd); two `--fd` did not work (both addresses timed out).

## Raw log
```
--- A=0.0.0.0 SO_REUSEADDR
B opts {'reuse': True}
B 127.0.0.1 OK
  accepted by: [('127.0.0.1', 21100)] (A is 0.0.0.0, B is 127.0.0.1)
B opts {}
B 127.0.0.1 REFUSED [Errno 48] Address already in use
B opts {'reuse': True, 'rport': True}
B 127.0.0.1 OK
  accepted by: [('127.0.0.1', 21102)] (A is 0.0.0.0, B is 127.0.0.1)
--- A=0.0.0.0 with REUSEADDR+REUSEPORT, B same 127.0.0.1
B 127.0.0.1 reuse+rport OK
  accepted by: [('127.0.0.1', 21103)]
--- A=127.0.0.1+LAN explicit, REUSEADDR
B 127.0.0.1 {'reuse': True} REFUSED [Errno 48] Address already in use
B 0.0.0.0 {'reuse': True} OK
B 127.0.0.1 {} REFUSED [Errno 48] Address already in use
B 0.0.0.0 {} REFUSED [Errno 48] Address already in use
B 127.0.0.1 {'reuse': True, 'rport': True} REFUSED [Errno 48] Address already in use
B 0.0.0.0 {'reuse': True, 'rport': True} OK
== E2 --http h11
/Users/dsameendra/Documents/Code/sentinel-eye/.venv/lib/python3.14/site-packages/uvicorn/protocols/websockets/websockets_impl.py:41: UvicornDeprecationWarning: The `websockets` implementation is deprecated, and `--ws websockets` will point at the `websockets-sansio` implementation in a future release. Use `--ws websockets-sansio` or `--ws auto` to switch now.
  warnings.warn(
sock ('127.0.0.1', 59197) ('127.0.0.1', 21200)
{"client":["127.0.0.1",59197],"server":["127.0.0.1",21200]}
b'HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\ndate: Thu, 17 Dec 2026 21:30:42 GMT\r\nserver: uvicorn\r\n\r\n\x81;{"client":["127'
== E2 --http httptools
/Users/dsameendra/Documents/Code/sentinel-eye/.venv/lib/python3.14/site-packages/uvicorn/protocols/websockets/websockets_impl.py:41: UvicornDeprecationWarning: The `websockets` implementation is deprecated, and `--ws websockets` will point at the `websockets-sansio` implementation in a future release. Use `--ws websockets-sansio` or `--ws auto` to switch now.
  warnings.warn(
sock ('127.0.0.1', 59198) ('127.0.0.1', 21200)
{"client":["127.0.0.1",59198],"server":["127.0.0.1",21200]}
b'HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\ndate: Thu, 17 Dec 2026 21:30:45 GMT\r\nserver: uvicorn\r\n\r\n\x81;{"client":["127'

######## APPENDIX (re-run, full raw) ########
### E1 extra: A=127.0.0.1:P + LAN:P (REUSEADDR), B=0.0.0.0:P (REUSEADDR)
$ python3 e1b.py 21600
listeners: [('127.0.0.1', 21600), ('192.168.1.159', 21600), ('0.0.0.0', 21600)]
connect 127.0.0.1 ok from ('127.0.0.1', 55971)
 accepted-by: ['A1(127.0.0.1)']
connect 192.168.1.159 ok from ('192.168.1.159', 55972)
 accepted-by: ['A1(127.0.0.1)']
(lsof)

### E2 exact bytes, one socket
$ uvicorn app:app --port 21610 --http h11 --no-proxy-headers --ws websockets ; python3 e2b.py 21610
socket local ('127.0.0.1', 55977) peer ('127.0.0.1', 21610)
>>> REQ1 b'GET /hello HTTP/1.1\r\nHost: x\r\n\r\n'
<<< RESP1 b'HTTP/1.1 200 OK\r\ndate: Fri, 18 Dec 2026 01:41:38 GMT\r\nserver: uvicorn\r\ncontent-length: 59\r\ncontent-type: application/json\r\n\r\n{"client":["127.0.0.1",55977],"server":["127.0.0.1",21610]}'
>>> REQ2 (same socket, local port 55977 ) b'GET /ws HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n'
<<< RESP2 b'HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\ndate: Fri, 18 Dec 2026 01:41:38 GMT\r\nserver: uvicorn\r\n\r\n\x81;{"client":["127.0.0.1",55977],"server":["127.0.0.1",21610]}\x88\x02\x03\xe8'
$ uvicorn app:app --port 21610 --http httptools --no-proxy-headers --ws websockets ; python3 e2b.py 21610
socket local ('127.0.0.1', 55978) peer ('127.0.0.1', 21610)
>>> REQ1 b'GET /hello HTTP/1.1\r\nHost: x\r\n\r\n'
<<< RESP1 b'HTTP/1.1 200 OK\r\ndate: Fri, 18 Dec 2026 01:41:40 GMT\r\nserver: uvicorn\r\ncontent-length: 59\r\ncontent-type: application/json\r\n\r\n{"client":["127.0.0.1",55978],"server":["127.0.0.1",21610]}'
>>> REQ2 (same socket, local port 55978 ) b'GET /ws HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n'
<<< RESP2 b'HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\ndate: Fri, 18 Dec 2026 01:41:40 GMT\r\nserver: uvicorn\r\n\r\n\x81;{"client":["127.0.0.1",55978],"server":["127.0.0.1",21610]}\x88\x02\x03\xe8'

### E3 proxy headers
$ uvicorn app:app --port 21620  ; GET /hello with X-Forwarded-For: 10.9.9.9 from 127.0.0.1
socket local ('127.0.0.1', 55979)
b'HTTP/1.1 200 OK\r\ndate: Fri, 18 Dec 2026 01:41:43 GMT\r\nserver: uvicorn\r\ncontent-length: 54\r\ncontent-type: application/json\r\n\r\n{"client":["10.9.9.9",0],"server":["127.0.0.1",21620]}'
$ uvicorn app:app --port 21620 --no-proxy-headers ; GET /hello with X-Forwarded-For: 10.9.9.9 from 127.0.0.1
socket local ('127.0.0.1', 55980)
b'HTTP/1.1 200 OK\r\ndate: Fri, 18 Dec 2026 01:41:45 GMT\r\nserver: uvicorn\r\ncontent-length: 59\r\ncontent-type: application/json\r\n\r\n{"client":["127.0.0.1",55980],"server":["127.0.0.1",21620]}'

### E1 extra, corrected (previous run left conn 1 unaccepted, so LAN line was stale). $ python3 e1c.py
connect to 127.0.0.1 -> accepted by A1(127.0.0.1) conn local ('127.0.0.1', 21630) peer ('127.0.0.1', 55981)
connect to 192.168.1.159 -> none readable

### E4 programmatic sockets
$ cat e4.py
import asyncio,socket,uvicorn
from app import app
def mk(h,p):
    s=socket.socket(); s.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1); s.bind((h,p)); s.set_inheritable(True); return s
async def main():
    srv=uvicorn.Server(uvicorn.Config(app,log_level="warning",proxy_headers=False))
    await srv.serve(sockets=[mk("127.0.0.1",21300),mk("192.168.1.159",21300)])
asyncio.run(main())
$ lsof -nP -iTCP:21300 -sTCP:LISTEN
COMMAND   PID       USER   FD   TYPE             DEVICE SIZE/OFF NODE NAME
Python  93494 dsameendra    6u  IPv4 0xaf1da067d52e8987      0t0  TCP 127.0.0.1:21300 (LISTEN)
Python  93494 dsameendra    7u  IPv4 0x8aa811c6823b92e7      0t0  TCP 192.168.1.159:21300 (LISTEN)
$ curl --noproxy * http://127.0.0.1:21300/hello
{"client":["127.0.0.1",55983],"server":["127.0.0.1",21300]}
$ curl --noproxy * http://192.168.1.159:21300/hello (sandbox: plain-socket control also never accepts on LAN IP)
curl: (28) Operation timed out after 3003 milliseconds with 0 bytes received
rc=28

### E4b --fd attempt (two --fd flags; fd passed as inherited TCP sockets)
$ python3 fds2.py
import socket,subprocess,sys,time,urllib.request
ss=[]
for h in ("127.0.0.1","192.168.1.159"):
    s=socket.socket();s.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1);s.bind((h,21301));s.set_inheritable(True);ss.append(s)
p=subprocess.Popen([sys.executable,"-m","uvicorn","app:app","--fd",str(ss[0].fileno()),"--fd",str(ss[1].fileno()),"--log-level","warning"],pass_fds=[s.fileno() for s in ss],stderr=subprocess.PIPE,text=True)
time.sleep(2)
for h in ("127.0.0.1","192.168.1.159"):
    try: print(h,urllib.request.urlopen(f"http://{h}:21301/hello",timeout=3).read())
    except Exception as e: print(h,"ERR",e)
p.terminate();print(p.communicate(timeout=5)[1][-300:])
127.0.0.1 ERR <urlopen error timed out>
192.168.1.159 ERR timed out

```
