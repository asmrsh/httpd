# `httpd`

<!-- readmeter:views -->
![README](https://github.com/LIghtJUNction/gh-readmeter/releases/download/portfolio-readmeters/repo-1479941028.gif)![README views (estimated)](https://img.shields.io/badge/dynamic/json?url=https%3A%2F%2Fapi.github.com%2Frepos%2FLIghtJUNction%2Fgh-readmeter%2Freleases%2Fassets%2F872106716&query=%24.download_count&label=README%20%E6%9F%A5%E7%9C%8B%E6%AC%A1%E6%95%B0%EF%BC%88%E4%BC%B0%E7%AE%97%EF%BC%89&style=flat-square&labelColor=24292f&color=087f70)
<!-- /readmeter:views -->

Pure x86_64 Linux GAS assembly **coroutine-powered non-blocking `epoll` HTTP/1.1 & HTTP/2 (`h2c`) server library** (`kind = "lib"`, zero libc, powered by [`coro`](https://github.com/asmrsh/coro)).

## Features

- **Multi-Protocol Support**:
  - **HTTP/1.0 & HTTP/1.1 Keep-Alive**: Persistent connections with `Connection: keep-alive` / `Connection: close` and `Content-Length` framing.
  - **HTTP/2 (`h2c`) Prior Knowledge**: Direct binary framing (`PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n`), `SETTINGS`, `PING`, `WINDOW_UPDATE`, `HEADERS`, `DATA`, and graceful `GOAWAY`, with RFC 7541 HPACK + canonical Huffman decoding.
  - **HTTP/1.1 `Upgrade: h2c`**: Automatic `101 Switching Protocols` upgrade to HTTP/2 Stream 1 and seamless continuation over HTTP/2 frames.
- **1 Coroutine Per Connection**: Uses `coro_create` / `coro_resume` / `coro_yield` / `coro_destroy` so non-blocking `read()` calls returning `EAGAIN` yield seamlessly back to the `epoll_wait` event loop.
- **Zero libc, Strict System V ABI**: Direct Linux `socket` / `setsockopt` / `bind` / `listen` / `accept4` / `epoll_create1` / `epoll_ctl` / `epoll_wait` syscalls.
- **Backward-Compatible Handler Callback**: Register `handler(rdi=req_ptr, rsi=client_fd, rdx=ctx)` and reply with `httpd_send_response(fd, status, content_type, body, body_len)` — responses are automatically encoded as HTTP/1.1 or HTTP/2 frames. `HttpdRequest` also exposes `HTTPD_REQ_PROTO` (`HTTPD_PROTO_HTTP10=0`, `HTTPD_PROTO_HTTP11=1`, `HTTPD_PROTO_HTTP2=2`) and `HTTPD_REQ_STREAM_ID`.

## Install & Use

```sh
asmr add httpd
asmr build
```

## Documentation

[Project documentation](https://asmrsh.github.io/httpd/) is generated from the package manifest and assembly source. Run `asmr docs` to open the same reference locally.
