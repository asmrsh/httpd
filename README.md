# `httpd`

Pure x86_64 Linux GAS assembly **coroutine-powered non-blocking `epoll` HTTP/1.1 server library** (`kind = "lib"`, zero libc, powered by [`coro`](https://github.com/asmrsh/coro)).

## Features

- **1 Coroutine Per Connection**: Uses `coro_create` / `coro_resume` / `coro_yield` / `coro_destroy` so non-blocking `read()` calls returning `EAGAIN` yield seamlessly back to the `epoll_wait` event loop.
- **Zero libc, Strict System V ABI**: Direct Linux `socket` / `setsockopt` / `bind` / `listen` / `accept4` / `epoll_create1` / `epoll_ctl` / `epoll_wait` syscalls.
- **Simple Handler Callback**: Register `handler(rdi=req_ptr, rsi=client_fd, rdx=ctx)` and reply with `httpd_send_response(fd, status, content_type, body, body_len)`.

## Install & Use

```sh
asmr add httpd
asmr build
```

## Documentation

[Project documentation](https://asmrsh.github.io/httpd/) is generated from the package manifest and assembly source. Run `asmr docs` to open the same reference locally.
