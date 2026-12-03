# src/httpd.s — Pure x86_64 Linux GAS coroutine + epoll HTTP/1.1 server library
# Powered by `coro` (stackful coroutines) + raw Linux epoll/socket syscalls (zero libc).

.include "coro/coro.inc"
.include "gas-macros/equ.inc"
.include "gas-macros/elf.inc"
.include "gas-macros/mmap.inc"

gas_equ SYS_, "READ, 0", "WRITE, 1", "CLOSE, 3", "MUNMAP, 11", "SOCKET, 41"
gas_equ SYS_, "BIND, 49", "LISTEN, 50", "SETSOCKOPT, 54"
gas_equ SYS_, "EPOLL_WAIT, 232", "EPOLL_CTL, 233", "ACCEPT4, 288", "EPOLL_CREATE1, 291"

.equ AF_INET,           2
.equ SOCK_STREAM_NB,    0x801    # SOCK_STREAM | SOCK_NONBLOCK
.equ SOL_SOCKET,        1
.equ SO_REUSEADDR,      2
gas_equ EPOLL_CTL_, "ADD, 1", "DEL, 2"
.equ EPOLLIN,           1
.equ EAGAIN_NEG,        -11
.equ EINVAL_NEG,        -22

.equ SRV_PAGE_SIZE,     4096

# HttpdServer offsets:
gas_equ SRV_, "LISTEN_FD, 0", "EPOLL_FD, 8", "HANDLER, 16", "CTX, 24", "RUNNING, 32", "HANDLED, 40"
.equ SRV_CONNS,         64       # 32 slots * 32 bytes = 1024 bytes
.equ SRV_EVENTS,        1152     # 32 epoll_event * 12 bytes = 384 bytes
.equ MAX_CONNS,         32

# ConnSlot offsets (32 bytes):
gas_equ CONN_, "FD, 0", "CORO, 8", "SRV, 16", "ACTIVE, 24"

# HttpdRequest offsets (32 bytes):
gas_equ REQ_, "METHOD, 0", "PATH, 8", "RAW, 16", "RAW_LEN, 24"

.section .rodata
hd_http_200:      .ascii "HTTP/1.1 200 OK\r\nContent-Type: "
.equ hd_http_200_len, . - hd_http_200
hd_http_404:      .ascii "HTTP/1.1 404 Not Found\r\nContent-Type: "
.equ hd_http_404_len, . - hd_http_404
hd_http_400:      .ascii "HTTP/1.1 400 Bad Request\r\nContent-Type: "
.equ hd_http_400_len, . - hd_http_400
hd_http_500:      .ascii "HTTP/1.1 500 Internal Server Error\r\nContent-Type: "
.equ hd_http_500_len, . - hd_http_500

hd_hdr_clen:      .ascii "\r\nContent-Length: "
.equ hd_hdr_clen_len, . - hd_hdr_clen
hd_hdr_end:       .ascii "\r\nConnection: close\r\n\r\n"
.equ hd_hdr_end_len, . - hd_hdr_end
hd_def_ctype:     .asciz "text/plain"
hd_def_body:      .ascii "httpd ok\n"
.equ hd_def_body_len, . - hd_def_body

.section .text

# Internal: httpd_strlen(rdi=str) -> rax=len
.section .text.httpd_strlen,"ax",@progbits
httpd_strlen:
    xorq  %rax, %rax
.Lhsl_loop:
    cmpb  $0, (%rdi,%rax,1)
    je    .Lhsl_done
    incq  %rax
    jmp   .Lhsl_loop
.Lhsl_done:
    ret

# Internal: httpd_write_all(rdi=fd, rsi=buf, rdx=len) -> rax=written or <0
.section .text.httpd_write_all,"ax",@progbits
httpd_write_all:
    pushq %r12
    pushq %r13
    pushq %r14
    movq  %rdi, %r12
    movq  %rsi, %r13
    movq  %rdx, %r14
    xorq  %rcx, %rcx
.Lhwa_loop:
    cmpq  %r14, %rcx
    jae   .Lhwa_ok
    pushq %rcx
    movq  $SYS_WRITE, %rax
    movq  %r12, %rdi
    leaq  (%r13,%rcx,1), %rsi
    movq  %r14, %rdx
    subq  %rcx, %rdx
    syscall
    popq  %rcx
    cmpq  $0, %rax
    jg    .Lhwa_adv
    cmpq  $EAGAIN_NEG, %rax
    je    .Lhwa_loop
    jmp   .Lhwa_done
.Lhwa_adv:
    addq  %rax, %rcx
    jmp   .Lhwa_loop
.Lhwa_ok:
    movq  %r14, %rax
.Lhwa_done:
    popq  %r14
    popq  %r13
    popq  %r12
    ret

# Internal: httpd_u64_to_dec(rdi=val, rsi=buf) -> rax=len
.section .text.httpd_u64_to_dec,"ax",@progbits
httpd_u64_to_dec:
    pushq %rbx
    movq  %rdi, %rax
    movq  %rsi, %r8
    testq %rax, %rax
    jnz   .Lhud_conv
    movb  $'0', (%r8)
    movq  $1, %rax
    jmp   .Lhud_done
.Lhud_conv:
    xorq  %rcx, %rcx
    movq  $10, %rbx
.Lhud_div:
    xorq  %rdx, %rdx
    divq  %rbx
    addb  $'0', %dl
    movb  %dl, (%r8,%rcx,1)
    incq  %rcx
    testq %rax, %rax
    jnz   .Lhud_div
    # Reverse [0..rcx)
    movq  %rcx, %rax
    xorq  %rdx, %rdx
    leaq  -1(%rcx), %r9
.Lhud_rev:
    cmpq  %r9, %rdx
    jae   .Lhud_done
    movb  (%r8,%rdx,1), %bl
    movb  (%r8,%r9,1), %r10b
    movb  %r10b, (%r8,%rdx,1)
    movb  %bl, (%r8,%r9,1)
    incq  %rdx
    decq  %r9
    jmp   .Lhud_rev
.Lhud_done:
    popq  %rbx
    ret

# httpd_send_response(rdi=fd, rsi=status, rdx=ctype, rcx=body, r8=body_len) -> rax
.gas_comdat httpd_send_response
.globl httpd_send_response
httpd_send_response:
    pushq %rbp
    movq  %rsp, %rbp
    pushq %r12
    pushq %r13
    pushq %r14
    pushq %r15
    subq  $48, %rsp             # [rsp..rsp+31] = dec buf

    movq  %rdi, %r12            # fd
    movq  %rdx, %r13            # ctype
    movq  %rcx, %r14            # body
    movq  %r8, %r15             # body_len

    testq %r13, %r13
    jnz   .Lhsr_st
    leaq  hd_def_ctype(%rip), %r13

.Lhsr_st:
    cmpq  $200, %rsi
    je    .Lhsr_200
    cmpq  $404, %rsi
    je    .Lhsr_404
    cmpq  $400, %rsi
    je    .Lhsr_400
    leaq  hd_http_500(%rip), %rsi
    movq  $hd_http_500_len, %rdx
    jmp   .Lhsr_wr_st
.Lhsr_200:
    leaq  hd_http_200(%rip), %rsi
    movq  $hd_http_200_len, %rdx
    jmp   .Lhsr_wr_st
.Lhsr_404:
    leaq  hd_http_404(%rip), %rsi
    movq  $hd_http_404_len, %rdx
    jmp   .Lhsr_wr_st
.Lhsr_400:
    leaq  hd_http_400(%rip), %rsi
    movq  $hd_http_400_len, %rdx

.Lhsr_wr_st:
    movq  %r12, %rdi
    call  httpd_write_all

    # Write Content-Type value
    movq  %r13, %rdi
    call  httpd_strlen
    movq  %r12, %rdi
    movq  %r13, %rsi
    movq  %rax, %rdx
    call  httpd_write_all

    # Write "\r\nContent-Length: "
    movq  %r12, %rdi
    leaq  hd_hdr_clen(%rip), %rsi
    movq  $hd_hdr_clen_len, %rdx
    call  httpd_write_all

    # Write decimal body_len
    movq  %r15, %rdi
    movq  %rsp, %rsi
    call  httpd_u64_to_dec
    movq  %r12, %rdi
    movq  %rsp, %rsi
    movq  %rax, %rdx
    call  httpd_write_all

    # Write "\r\nConnection: close\r\n\r\n"
    movq  %r12, %rdi
    leaq  hd_hdr_end(%rip), %rsi
    movq  $hd_hdr_end_len, %rdx
    call  httpd_write_all

    # Write body if len > 0
    testq %r15, %r15
    jz    .Lhsr_ok
    movq  %r12, %rdi
    movq  %r14, %rsi
    movq  %r15, %rdx
    call  httpd_write_all

.Lhsr_ok:
    movq  %r15, %rax
    addq  $48, %rsp
    popq  %r15
    popq  %r14
    popq  %r13
    popq  %r12
    popq  %rbp
    ret

# Coroutine worker: httpd_conn_worker(rdi=conn_slot)
# Runs inside its own stackful `coro` stack! Yields on EAGAIN until full HTTP request arrives.
.section .text.httpd_conn_worker,"ax",@progbits
httpd_conn_worker:
    pushq %rbp
    movq  %rsp, %rbp
    pushq %rbx
    pushq %r12
    pushq %r13
    pushq %r14
    pushq %r15
    subq  $2104, %rsp           # [rsp..rsp+31]=HttpdRequest, [rsp+32..rsp+2079]=2048B read buf

    movq  %rdi, %r12            # conn_slot
    movq  CONN_FD(%r12), %r13   # client_fd
    movq  CONN_SRV(%r12), %r14  # server
    xorq  %r15, %r15            # total_read

.Lhcw_read:
    movq  $2047, %rdx
    subq  %r15, %rdx
    jz    .Lhcw_parse
    movq  $SYS_READ, %rax
    movq  %r13, %rdi
    leaq  32(%rsp,%r15,1), %rsi
    syscall
    cmpq  $0, %rax
    jg    .Lhcw_got
    cmpq  $EAGAIN_NEG, %rax
    jne   .Lhcw_parse           # EOF or error -> finish
    # Non-blocking socket has no data yet -> yield coroutine back to epoll loop!
    xorq  %rdi, %rdi
    call  coro_yield
    jmp   .Lhcw_read

.Lhcw_got:
    addq  %rax, %r15
    # Check if we have at least the request line (\n)
    xorq  %rcx, %rcx
.Lhcw_scan_nl:
    cmpq  %r15, %rcx
    jae   .Lhcw_need_more
    cmpb  $'\n', 32(%rsp,%rcx,1)
    je    .Lhcw_parse
    incq  %rcx
    jmp   .Lhcw_scan_nl
.Lhcw_need_more:
    xorq  %rdi, %rdi
    call  coro_yield
    jmp   .Lhcw_read

.Lhcw_parse:
    testq %r15, %r15
    jz    .Lhcw_done
    movb  $0, 32(%rsp,%r15,1)

    # Parse "METHOD PATH HTTP/1.1\r\n" in-place
    leaq  32(%rsp), %rbx
    movq  %rbx, REQ_RAW(%rsp)
    movq  %r15, REQ_RAW_LEN(%rsp)
    movq  %rbx, REQ_METHOD(%rsp)
    movq  %rbx, REQ_PATH(%rsp)

    # Find first space -> NUL terminate method
    movq  %rbx, %rcx
.Lhcw_sp1:
    movzbl (%rcx), %eax
    testb %al, %al
    jz    .Lhcw_dispatch
    cmpb  $' ', %al
    je    .Lhcw_found_sp1
    incq  %rcx
    jmp   .Lhcw_sp1
.Lhcw_found_sp1:
    movb  $0, (%rcx)
    incq  %rcx
    movq  %rcx, REQ_PATH(%rsp)

    # Find second space or CR/LF -> NUL terminate path
.Lhcw_sp2:
    movzbl (%rcx), %eax
    testb %al, %al
    jz    .Lhcw_dispatch
    cmpb  $' ', %al
    je    .Lhcw_term_path
    cmpb  $'\r', %al
    je    .Lhcw_term_path
    cmpb  $'\n', %al
    je    .Lhcw_term_path
    incq  %rcx
    jmp   .Lhcw_sp2
.Lhcw_term_path:
    movb  $0, (%rcx)

.Lhcw_dispatch:
    movq  SRV_HANDLER(%r14), %rax
    testq %rax, %rax
    jz    .Lhcw_default
    movq  %rsp, %rdi            # req_ptr
    movq  %r13, %rsi            # client_fd
    movq  SRV_CTX(%r14), %rdx   # ctx
    call  *%rax
    jmp   .Lhcw_done

.Lhcw_default:
    movq  %r13, %rdi
    movq  $200, %rsi
    leaq  hd_def_ctype(%rip), %rdx
    leaq  hd_def_body(%rip), %rcx
    movq  $hd_def_body_len, %r8
    call  httpd_send_response

.Lhcw_done:
    xorq  %rax, %rax
    addq  $2104, %rsp
    popq  %r15
    popq  %r14
    popq  %r13
    popq  %r12
    popq  %rbx
    popq  %rbp
    ret

# Internal: httpd_close_conn(rdi=srv, rsi=slot)
.section .text.httpd_close_conn,"ax",@progbits
httpd_close_conn:
    pushq %r12
    pushq %r13
    movq  %rdi, %r12
    movq  %rsi, %r13

    # Remove from epoll
    movq  $SYS_EPOLL_CTL, %rax
    movq  SRV_EPOLL_FD(%r12), %rdi
    movq  $EPOLL_CTL_DEL, %rsi
    movq  CONN_FD(%r13), %rdx
    xorq  %r10, %r10
    syscall

    # Close socket fd
    movq  $SYS_CLOSE, %rax
    movq  CONN_FD(%r13), %rdi
    syscall

    # Destroy coroutine
    movq  CONN_CORO(%r13), %rdi
    testq %rdi, %rdi
    jz    .Lhcc_clr
    call  coro_destroy
.Lhcc_clr:
    movq  $0, CONN_CORO(%r13)
    movq  $0, CONN_ACTIVE(%r13)
    popq  %r13
    popq  %r12
    ret

# httpd_create(rdi=port) -> rax = server_ptr (or 0 on failure)
.gas_comdat httpd_create
.globl httpd_create
httpd_create:
    pushq %rbp
    movq  %rsp, %rbp
    pushq %r12
    pushq %r13
    pushq %r14
    subq  $32, %rsp             # [rsp..15]=sockaddr_in, [rsp+16..19]=optval

    movq  %rdi, %r12            # port

    # socket(AF_INET, SOCK_STREAM|SOCK_NONBLOCK, 0)
    movq  $SYS_SOCKET, %rax
    movq  $AF_INET, %rdi
    movq  $SOCK_STREAM_NB, %rsi
    xorq  %rdx, %rdx
    syscall
    testq %rax, %rax
    js    .Lhc_fail
    movq  %rax, %r13            # listen_fd

    # setsockopt(listen_fd, SOL_SOCKET, SO_REUSEADDR, &one, 4)
    movl  $1, 16(%rsp)
    movq  $SYS_SETSOCKOPT, %rax
    movq  %r13, %rdi
    movq  $SOL_SOCKET, %rsi
    movq  $SO_REUSEADDR, %rdx
    leaq  16(%rsp), %r10
    movq  $4, %r8
    syscall

    # Build sockaddr_in on stack
    movq  $0, 0(%rsp)
    movq  $0, 8(%rsp)
    movw  $AF_INET, 0(%rsp)
    movl  %r12d, %eax
    xchgb %al, %ah              # htons(port)
    movw  %ax, 2(%rsp)

    # bind(listen_fd, &addr, 16)
    movq  $SYS_BIND, %rax
    movq  %r13, %rdi
    movq  %rsp, %rsi
    movq  $16, %rdx
    syscall
    testq %rax, %rax
    js    .Lhc_close_lfd

    # listen(listen_fd, 128)
    movq  $SYS_LISTEN, %rax
    movq  %r13, %rdi
    movq  $128, %rsi
    syscall
    testq %rax, %rax
    js    .Lhc_close_lfd

    # epoll_create1(0)
    movq  $SYS_EPOLL_CREATE1, %rax
    xorq  %rdi, %rdi
    syscall
    testq %rax, %rax
    js    .Lhc_close_lfd
    movq  %rax, %r14            # epoll_fd

    # Register listen_fd in epoll (data.u64 = 0 sentinel for listener)
    movl  $EPOLLIN, 0(%rsp)
    movq  $0, 4(%rsp)
    movq  $SYS_EPOLL_CTL, %rax
    movq  %r14, %rdi
    movq  $EPOLL_CTL_ADD, %rsi
    movq  %r13, %rdx
    movq  %rsp, %r10
    syscall
    testq %rax, %rax
    js    .Lhc_close_ep

    # Allocate 4KB server state via mmap
    gas_mmap_rw $SRV_PAGE_SIZE
    cmpq  $-4095, %rax
    jae   .Lhc_close_ep

    movq  %r13, SRV_LISTEN_FD(%rax)
    movq  %r14, SRV_EPOLL_FD(%rax)
    movq  $1, SRV_RUNNING(%rax)
    jmp   .Lhc_done

.Lhc_close_ep:
    movq  $SYS_CLOSE, %rax
    movq  %r14, %rdi
    syscall
.Lhc_close_lfd:
    movq  $SYS_CLOSE, %rax
    movq  %r13, %rdi
    syscall
.Lhc_fail:
    xorq  %rax, %rax
.Lhc_done:
    addq  $32, %rsp
    popq  %r14
    popq  %r13
    popq  %r12
    popq  %rbp
    ret

# httpd_set_handler(rdi=srv, rsi=handler_fn, rdx=ctx) -> rax (0 ok, <0 err)
.gas_comdat httpd_set_handler
.globl httpd_set_handler
httpd_set_handler:
    testq %rdi, %rdi
    jz    .Lhsh_err
    movq  %rsi, SRV_HANDLER(%rdi)
    movq  %rdx, SRV_CTX(%rdi)
    xorq  %rax, %rax
    ret
.Lhsh_err:
    movq  $EINVAL_NEG, %rax
    ret

# httpd_stop(rdi=srv) -> void
.gas_comdat httpd_stop
.globl httpd_stop
httpd_stop:
    testq %rdi, %rdi
    jz    .Lhst_ret
    movq  $0, SRV_RUNNING(%rdi)
.Lhst_ret:
    ret

# httpd_step(rdi=srv, rsi=timeout_ms) -> rax = completed connections in this tick (or <0)
.gas_comdat httpd_step
.globl httpd_step
httpd_step:
    pushq %rbp
    movq  %rsp, %rbp
    pushq %rbx
    pushq %r12
    pushq %r13
    pushq %r14
    pushq %r15
    subq  $24, %rsp             # [rsp..11]=epoll_event

    testq %rdi, %rdi
    jz    .Lhs_einval

    movq  %rdi, %r12            # srv
    movq  %rsi, %r10            # timeout_ms for epoll_wait
    xorq  %r15, %r15            # completed_in_tick

    # epoll_wait(epoll_fd, &srv->events, MAX_CONNS, timeout_ms)
    movq  $SYS_EPOLL_WAIT, %rax
    movq  SRV_EPOLL_FD(%r12), %rdi
    leaq  SRV_EVENTS(%r12), %rsi
    movq  $MAX_CONNS, %rdx
    syscall
    cmpq  $0, %rax
    jle   .Lhs_done

    movq  %rax, %r13            # nfds
    xorq  %r14, %r14            # i = 0

.Lhs_ev_loop:
    cmpq  %r13, %r14
    jae   .Lhs_done

    # epoll_event is 12 bytes: offset = r14 * 12 = r14*8 + r14*4
    leaq  (%r14,%r14,2), %rax
    shlq  $2, %rax
    leaq  SRV_EVENTS(%r12,%rax,1), %rcx
    movq  4(%rcx), %rbx         # event.data.u64 (0 = listen_fd, else conn_slot ptr)

    testq %rbx, %rbx
    jnz   .Lhs_conn_ev

    # Listener ready: accept all pending non-blocking connections
.Lhs_accept_loop:
    movq  $SYS_ACCEPT4, %rax
    movq  SRV_LISTEN_FD(%r12), %rdi
    xorq  %rsi, %rsi
    xorq  %rdx, %rdx
    movq  $0x800, %r10          # SOCK_NONBLOCK
    syscall
    testq %rax, %rax
    js    .Lhs_next_ev
    movq  %rax, %rbx            # client_fd

    # Find free ConnSlot in SRV_CONNS
    xorq  %rcx, %rcx
.Lhs_find_slot:
    cmpq  $MAX_CONNS, %rcx
    jae   .Lhs_no_slot
    movq  %rcx, %rax
    shlq  $5, %rax              # * 32
    leaq  SRV_CONNS(%r12,%rax,1), %rsi
    cmpq  $0, CONN_ACTIVE(%rsi)
    je    .Lhs_got_slot
    incq  %rcx
    jmp   .Lhs_find_slot

.Lhs_no_slot:
    movq  $SYS_CLOSE, %rax
    movq  %rbx, %rdi
    syscall
    jmp   .Lhs_accept_loop

.Lhs_got_slot:
    # rsi = conn_slot, rbx = client_fd
    movq  %rbx, CONN_FD(%rsi)
    movq  %r12, CONN_SRV(%rsi)
    movq  $1, CONN_ACTIVE(%rsi)
    pushq %rsi

    # Create stackful coroutine for this connection: coro_create(worker, slot, 0)
    leaq  httpd_conn_worker(%rip), %rdi
    # rsi already holds conn_slot
    xorq  %rdx, %rdx
    call  coro_create
    popq  %rsi
    testq %rax, %rax
    jz    .Lhs_coro_fail
    movq  %rax, CONN_CORO(%rsi)

    # Register client_fd in epoll with data.u64 = conn_slot
    movl  $EPOLLIN, 0(%rsp)
    movq  %rsi, 4(%rsp)
    pushq %rsi
    movq  $SYS_EPOLL_CTL, %rax
    movq  SRV_EPOLL_FD(%r12), %rdi
    movq  $EPOLL_CTL_ADD, %rsi
    movq  (%rsp), %rcx
    movq  CONN_FD(%rcx), %rdx
    leaq  8(%rsp), %r10         # rsp+8 because we pushed rsi
    syscall
    popq  %rsi

    # Immediately resume coroutine once (handles fast requests in 1 shot!)
    pushq %rsi
    movq  CONN_CORO(%rsi), %rdi
    xorq  %rsi, %rsi
    call  coro_resume
    popq  %rsi

    pushq %rsi
    movq  CONN_CORO(%rsi), %rdi
    call  coro_status
    popq  %rsi
    cmpq  $CORO_DEAD, %rax
    jne   .Lhs_accept_loop

    movq  %r12, %rdi
    call  httpd_close_conn
    incq  %r15
    incq  SRV_HANDLED(%r12)
    jmp   .Lhs_accept_loop

.Lhs_coro_fail:
    movq  $0, CONN_ACTIVE(%rsi)
    movq  $SYS_CLOSE, %rax
    movq  %rbx, %rdi
    syscall
    jmp   .Lhs_accept_loop

.Lhs_conn_ev:
    # rbx = conn_slot
    cmpq  $0, CONN_ACTIVE(%rbx)
    je    .Lhs_next_ev
    movq  CONN_CORO(%rbx), %rdi
    xorq  %rsi, %rsi
    call  coro_resume

    movq  CONN_CORO(%rbx), %rdi
    call  coro_status
    cmpq  $CORO_DEAD, %rax
    jne   .Lhs_next_ev

    movq  %r12, %rdi
    movq  %rbx, %rsi
    call  httpd_close_conn
    incq  %r15
    incq  SRV_HANDLED(%r12)

.Lhs_next_ev:
    incq  %r14
    jmp   .Lhs_ev_loop

.Lhs_done:
    movq  %r15, %rax
    jmp   .Lhs_ret
.Lhs_einval:
    movq  $EINVAL_NEG, %rax
.Lhs_ret:
    addq  $24, %rsp
    popq  %r15
    popq  %r14
    popq  %r13
    popq  %r12
    popq  %rbx
    popq  %rbp
    ret

# httpd_serve(rdi=srv) -> rax (0 ok, <0 err)
.gas_comdat httpd_serve
.globl httpd_serve
httpd_serve:
    pushq %r12
    testq %rdi, %rdi
    jz    .Lhsv_err
    movq  %rdi, %r12
    movq  $1, SRV_RUNNING(%r12)
.Lhsv_loop:
    cmpq  $0, SRV_RUNNING(%r12)
    je    .Lhsv_ok
    movq  %r12, %rdi
    movq  $100, %rsi            # 100ms epoll timeout
    call  httpd_step
    jmp   .Lhsv_loop
.Lhsv_ok:
    xorq  %rax, %rax
    jmp   .Lhsv_ret
.Lhsv_err:
    movq  $EINVAL_NEG, %rax
.Lhsv_ret:
    popq  %r12
    ret

# httpd_destroy(rdi=srv) -> rax (0 ok, <0 err)
.gas_comdat httpd_destroy
.globl httpd_destroy
httpd_destroy:
    pushq %r12
    pushq %r13
    testq %rdi, %rdi
    jz    .Lhd_err
    movq  %rdi, %r12

    # Close any remaining active connections
    xorq  %r13, %r13
.Lhd_cl_loop:
    cmpq  $MAX_CONNS, %r13
    jae   .Lhd_close_fds
    movq  %r13, %rax
    shlq  $5, %rax
    leaq  SRV_CONNS(%r12,%rax,1), %rsi
    cmpq  $0, CONN_ACTIVE(%rsi)
    je    .Lhd_cl_next
    movq  %r12, %rdi
    call  httpd_close_conn
.Lhd_cl_next:
    incq  %r13
    jmp   .Lhd_cl_loop

.Lhd_close_fds:
    movq  $SYS_CLOSE, %rax
    movq  SRV_EPOLL_FD(%r12), %rdi
    syscall

    movq  $SYS_CLOSE, %rax
    movq  SRV_LISTEN_FD(%r12), %rdi
    syscall

    movq  $SYS_MUNMAP, %rax
    movq  %r12, %rdi
    movq  $SRV_PAGE_SIZE, %rsi
    syscall

    xorq  %rax, %rax
    jmp   .Lhd_ret
.Lhd_err:
    movq  $EINVAL_NEG, %rax
.Lhd_ret:
    popq  %r13
    popq  %r12
    ret
