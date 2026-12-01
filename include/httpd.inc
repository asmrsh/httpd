.ifndef HTTPD_INC
.equ HTTPD_INC, 1

# HttpdRequest struct layout (passed in rdi to handler(req, fd, ctx)):
.equ HTTPD_REQ_METHOD,   0    # const char* (e.g. "GET")
.equ HTTPD_REQ_PATH,     8    # const char* (e.g. "/hello")
.equ HTTPD_REQ_RAW,      16   # const char* (raw request bytes)
.equ HTTPD_REQ_RAW_LEN,  24   # u64

# API (Linux x86_64 System V ABI):
#   httpd_create(rdi=port)                                                    -> rax (server_ptr or 0)
#   httpd_set_handler(rdi=srv, rsi=handler_fn, rdx=ctx)                       -> rax (0 ok, <0 err)
#   httpd_send_response(rdi=fd, rsi=status, rdx=ctype, rcx=body, r8=body_len) -> rax (bytes or <0)
#   httpd_step(rdi=srv, rsi=timeout_ms)                                       -> rax (completed conns or <0)
#   httpd_serve(rdi=srv)                                                      -> rax (0 ok)
#   httpd_stop(rdi=srv)                                                       -> void
#   httpd_destroy(rdi=srv)                                                    -> rax (0 ok)

.endif
