"""Backend launcher for the Sentinel Eye Mac app (PLAN U-98, docs/mac/SPEC.md SEC-a2 "LAN bind" and "Proxy headers").

Run as `python3.14 -I -B Resources/launch.py script serve.py --port P --bind ADDR [--bind ADDR ...]`.

Why this is not the uvicorn CLI (D-18 rev 2, E3/E4 measured): the CLI cannot take two sockets, and by default uvicorn
trusts X-Forwarded-For from loopback, which would let a relay choose the client endpoint the hello proof is bound to.
So this pre-binds one explicit socket per --bind address (127.0.0.1 and, with LAN on, the LAN interface address) and
serves them from one programmatic Server with proxy_headers=False. Never a wildcard address: a wildcard socket can be
shadowed by a more specific bind (E1). SO_REUSEADDR only, never SO_REUSEPORT. Everything is validated before anything
is bound; a refusal is one line, a non-zero exit and no listener. The environment never selects the address or port.
"""
import argparse
import ipaddress
import os
import socket
import sys

import uvicorn


def refuse(why):
    sys.stderr.write("serve: refused: " + why + "\n")
    sys.stderr.flush()
    sys.exit(2)


class _Parser(argparse.ArgumentParser):
    def error(self, message):
        refuse("bad arguments")


def parse_port(text):
    # decimal digits only, no sign, no leading zero, 1..65535
    if not (text.isascii() and text.isdigit()) or text[0] == "0" or int(text) > 65535:
        refuse("bad port")
    return int(text)


def parse_bind(text):
    # IP literals only: a hostname, brackets, a zone id or leading zeros is refused, and so is any wildcard
    try:
        ip = ipaddress.ip_address(text)
    except ValueError:
        refuse("bind address is not an IP literal")
    if ip.is_unspecified:
        refuse("a wildcard bind address is not allowed")
    return str(ip), ip.version


def main(argv):
    ap = _Parser(add_help=False, allow_abbrev=False)
    ap.add_argument("--port", required=True)
    ap.add_argument("--bind", action="append", required=True)
    args = ap.parse_args(argv)
    port = parse_port(args.port)
    wanted = []
    for b in args.bind:
        addr = parse_bind(b)
        if addr not in wanted:
            wanted.append(addr)

    sockets = []
    try:
        for host, version in wanted:
            s = socket.socket(socket.AF_INET6 if version == 6 else socket.AF_INET, socket.SOCK_STREAM)
            sockets.append(s)
            s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            if version == 6:
                s.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
            s.bind((host, port))
            s.set_inheritable(True)
    except OSError:
        for s in sockets:
            s.close()
        refuse("cannot bind the requested address")

    import server   # flat import: launch.py put Resources/app first on sys.path
    config = uvicorn.Config(server.app, proxy_headers=False, log_level="info")
    uvicorn.Server(config).run(sockets=sockets)


if __name__ == "__main__":
    main(sys.argv[1:])
