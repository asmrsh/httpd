# src/httpd.s — Pure x86_64 Linux GAS coroutine + epoll HTTP/1.1 & HTTP/2 (h2c) server library
# Powered by `coro` (stackful coroutines) + raw Linux epoll/socket syscalls (zero libc).

.include "asmr-reuse/gas-macros/gas_pop.inc"
.include "asmr-reuse/gas-macros/gas_push.inc"
.include "coro/coro.inc"
.include "gas-macros/equ.inc"
.include "gas-macros/elf.inc"
.include "gas-macros/mmap.inc"

# Close an fd with the raw Linux result in %rax.
.macro close_fd fd
    movq  $SYS_CLOSE, %rax
    movq  \fd, %rdi
    syscall
.endm

gas_equ SYS_, "READ, 0", "WRITE, 1", "CLOSE, 3", "MUNMAP, 11", "SOCKET, 41"
.equ SYS_SHUTDOWN,      48
gas_equ SYS_, "BIND, 49", "LISTEN, 50", "SETSOCKOPT, 54"
.equ SHUT_WR,           1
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

# HttpdRequest offsets (48 bytes):
gas_equ REQ_, "METHOD, 0", "PATH, 8", "RAW, 16", "RAW_LEN, 24"
.equ REQ_PROTO,         32
.equ REQ_STREAM_ID,     40

gas_equ PROTO_, "HTTP10, 0", "HTTP11, 1", "HTTP2, 2"

# HTTP/2 constants (RFC 9113):
gas_equ H2_, "FRAME_DATA, 0", "FRAME_HEADERS, 1", "FRAME_PRIORITY, 2", "FRAME_RST, 3"
gas_equ H2_, "FRAME_SETTINGS, 4", "FRAME_PING, 6", "FRAME_GOAWAY, 7", "FRAME_WINUPD, 8"

gas_equ H2_, "FLAG_END_STREAM, 0x01", "FLAG_ACK, 0x01", "FLAG_END_HEADERS, 0x04"
gas_equ H2_, "FLAG_PADDED, 0x08", "FLAG_PRIORITY, 0x20", "MAX_FRAME_SIZE, 16384"

# Worker stack layout (relative to %rsp in httpd_conn_worker):
.equ WK_REQ,            0        # 48 bytes: HttpdRequest
.equ WK_METHOD_BUF,     48       # 32 bytes
.equ WK_PATH_BUF,       80       # 1024 bytes
.equ WK_PEND_METHOD,    1104     # 32 bytes
.equ WK_PEND_PATH,      1136     # 1024 bytes
.equ WK_BUF_LEN,        2160     # u64
.equ WK_PEND_SID,       2168     # u64
.equ WK_PEND_BLEN,      2176     # u64
.equ WK_KEEPALIVE,      2184     # u64
.equ WK_WANTS_H2C,      2192     # u64
.equ WK_HAS_H2SET,      2200     # u64
.equ WK_CONTENT_LEN,    2208     # u64
.equ WK_HDR_END,        2216     # u64
.equ WK_PROTO,          2224     # u64
.equ WK_READ_BUF,       2240     # 16400 bytes
.equ WK_READ_CAP,       16400
.equ WK_PEND_BODY,      18640    # 4096 bytes
.equ WK_PEND_BCAP,      4096
.equ WK_FRAME_SIZE,     22744    # 22744 + 6*8(saved)=22792 -> +8(ret)=22800 (16-byte aligned)

.section .bss
.align 8
hd_cur_active:    .quad 0
hd_cur_fd:        .quad 0
hd_cur_proto:     .quad 0
hd_cur_keepalive: .quad 0
hd_cur_stream_id: .quad 0

.section .rodata
hd_http_200:      .ascii "HTTP/1.1 200 OK\r\nContent-Type: "
.equ hd_http_200_len, . - hd_http_200
hd_http_404:      .ascii "HTTP/1.1 404 Not Found\r\nContent-Type: "
.equ hd_http_404_len, . - hd_http_404
hd_http_400:      .ascii "HTTP/1.1 400 Bad Request\r\nContent-Type: "
.equ hd_http_400_len, . - hd_http_400
hd_http_500:      .ascii "HTTP/1.1 500 Internal Server Error\r\nContent-Type: "
.equ hd_http_500_len, . - hd_http_500

hd_http_101:      .ascii "HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: h2c\r\n\r\n"
.equ hd_http_101_len, . - hd_http_101

hd_hdr_clen:      .ascii "\r\nContent-Length: "
.equ hd_hdr_clen_len, . - hd_hdr_clen
hd_hdr_end_close: .ascii "\r\nConnection: close\r\n\r\n"
.equ hd_hdr_end_close_len, . - hd_hdr_end_close
hd_hdr_end_ka:    .ascii "\r\nConnection: keep-alive\r\n\r\n"
.equ hd_hdr_end_ka_len, . - hd_hdr_end_ka
hd_def_ctype:     .asciz "text/plain"
hd_def_body:      .ascii "httpd ok\n"
.equ hd_def_body_len, . - hd_def_body

# HTTP/2 client connection preface (24 bytes, RFC 9113 §3.4)
hd_h2_preface:    .ascii "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"
.equ hd_h2_preface_len, 24

# Server initial SETTINGS: HEADER_TABLE_SIZE(0x0001) = 0 (15 bytes total)
hd_h2_srv_settings:
    .byte 0x00, 0x00, 0x06, 0x04, 0x00, 0x00, 0x00, 0x00, 0x00
    .byte 0x00, 0x01, 0x00, 0x00, 0x00, 0x00
.equ hd_h2_srv_settings_len, 15

# SETTINGS ACK (9 bytes)
hd_h2_settings_ack:
    .byte 0x00, 0x00, 0x00, 0x04, 0x01, 0x00, 0x00, 0x00, 0x00
.equ hd_h2_settings_ack_len, 9

# GOAWAY NO_ERROR with last_stream_id = 0x7fffffff (17 bytes, RFC 9113 §6.8)
hd_h2_goaway_ok:
    .byte 0x00, 0x00, 0x08, 0x07, 0x00, 0x00, 0x00, 0x00, 0x00
    .byte 0x7f, 0xff, 0xff, 0xff, 0x00, 0x00, 0x00, 0x00
.equ hd_h2_goaway_ok_len, 17

# Header name & token constants for HTTP/1.x & HPACK matching
hd_s_http10:      .ascii "HTTP/1.0"
hd_s_clen:        .ascii "content-length:"
hd_s_conn:        .ascii "connection:"
hd_s_upgrade:     .ascii "upgrade:"
hd_s_h2set:       .ascii "http2-settings:"
hd_s_close:       .ascii "close"
hd_s_keepalive:   .ascii "keep-alive"
hd_s_h2c:         .ascii "h2c"
hd_s_get:         .asciz "GET"
hd_s_post:        .asciz "POST"
hd_s_slash:       .asciz "/"
hd_s_index:       .asciz "/index.html"
hd_s_pmethod:     .asciz ":method"
hd_s_ppath:       .asciz ":path"

# RFC 7541 Appendix B canonical HPACK Huffman decode tables (287 bytes)
hd_huff_counts:
    .byte 0, 0, 0, 0, 0, 10, 26, 32, 6, 0, 5, 3, 2, 6, 2, 3, 0, 0, 0, 3, 8, 13, 26, 29, 12, 4, 15, 19, 29, 0, 3
hd_huff_syms:
    .byte 48, 49, 50, 97, 99, 101, 105, 111, 115, 116, 32, 37, 45, 46, 47, 51
    .byte 52, 53, 54, 55, 56, 57, 61, 65, 95, 98, 100, 102, 103, 104, 108, 109
    .byte 110, 112, 114, 117, 58, 66, 67, 68, 69, 70, 71, 72, 73, 74, 75, 76
    .byte 77, 78, 79, 80, 81, 82, 83, 84, 85, 86, 87, 89, 106, 107, 113, 118
    .byte 119, 120, 121, 122, 38, 42, 44, 59, 88, 90, 33, 34, 40, 41, 63, 39
    .byte 43, 124, 35, 62, 0, 36, 64, 91, 93, 126, 94, 125, 60, 96, 123, 92
    .byte 195, 208, 128, 130, 131, 162, 184, 194, 224, 226, 153, 161, 167, 172, 176, 177
    .byte 179, 209, 216, 217, 227, 229, 230, 129, 132, 133, 134, 136, 146, 154, 156, 160
    .byte 163, 164, 169, 170, 173, 178, 181, 185, 186, 187, 189, 190, 196, 198, 228, 232
    .byte 233, 1, 135, 137, 138, 139, 140, 141, 143, 147, 149, 150, 151, 152, 155, 157
    .byte 158, 165, 166, 168, 174, 175, 180, 182, 183, 188, 191, 197, 231, 239, 9, 142
    .byte 144, 145, 148, 159, 171, 206, 215, 225, 236, 237, 199, 207, 234, 235, 192, 193
    .byte 200, 201, 202, 205, 210, 213, 218, 219, 238, 240, 242, 243, 255, 203, 204, 211
    .byte 212, 214, 221, 222, 223, 241, 244, 245, 246, 247, 248, 250, 251, 252, 253, 254
    .byte 2, 3, 4, 5, 6, 7, 8, 11, 12, 14, 15, 16, 17, 18, 19, 20
    .byte 21, 23, 24, 25, 26, 27, 28, 29, 30, 31, 127, 220, 249, 10, 13, 22

.section .text

# Internal: httpd_streq(rdi=a, rsi=b) -> rax (1 if equal, 0 else)
httpd_streq:
    xorq  %rcx, %rcx
.Lhse_loop:
    movzbl (%rdi,%rcx,1), %eax
    movzbl (%rsi,%rcx,1), %edx
    cmpb  %dl, %al
    jne   .Lhse_no
    testb %al, %al
    jz    .Lhse_yes
    incq  %rcx
    jmp   .Lhse_loop
.Lhse_yes:
    movq  $1, %rax
    ret
.Lhse_no:
    xorq  %rax, %rax
    ret

# Internal: httpd_copy_cstr(rdi=dst, rsi=src, rdx=max_cap) -> rax=copied_len
httpd_copy_cstr:
    xorq  %rcx, %rcx
    testq %rdx, %rdx
    jz    .Lhcc_done
    decq  %rdx
.Lhcc_loop:
    cmpq  %rdx, %rcx
    jae   .Lhcc_term
    movzbl (%rsi,%rcx,1), %eax
    testb %al, %al
    jz    .Lhcc_term
    movb  %al, (%rdi,%rcx,1)
    incq  %rcx
    jmp   .Lhcc_loop
.Lhcc_term:
    movb  $0, (%rdi,%rcx,1)
.Lhcc_done:
    movq  %rcx, %rax
    ret

# Internal: httpd_memeq(rdi=a, rsi=b, rdx=len) -> rax (1 if equal, 0 else)
httpd_memeq:
    xorq  %rcx, %rcx
.Lhme_loop:
    cmpq  %rdx, %rcx
    jae   .Lhme_yes
    movzbl (%rdi,%rcx,1), %eax
    cmpb  (%rsi,%rcx,1), %al
    jne   .Lhme_no
    incq  %rcx
    jmp   .Lhme_loop
.Lhme_yes:
    movq  $1, %rax
    ret
.Lhme_no:
    xorq  %rax, %rax
    ret

# Internal: httpd_strncaseeq(rdi=s1, rsi=s2_lower, rdx=n) -> rax (1 if equal, 0 else)
httpd_strncaseeq:
    xorq  %rcx, %rcx
.Lhsc_loop:
    cmpq  %rdx, %rcx
    jae   .Lhsc_yes
    movzbl (%rdi,%rcx,1), %eax
    cmpb  $'A', %al
    jb    .Lhsc_cmp
    cmpb  $'Z', %al
    ja    .Lhsc_cmp
    addb  $32, %al
.Lhsc_cmp:
    cmpb  (%rsi,%rcx,1), %al
    jne   .Lhsc_no
    incq  %rcx
    jmp   .Lhsc_loop
.Lhsc_yes:
    movq  $1, %rax
    ret
.Lhsc_no:
    xorq  %rax, %rax
    ret

# Internal: httpd_contains_ci(rdi=hay, rsi=hay_len, rdx=needle_lower, rcx=needle_len) -> rax (1 or 0)
httpd_contains_ci:
    gas_push r12, r13, r14, r15
    movq  %rdi, %r12
    movq  %rsi, %r13
    movq  %rdx, %r14
    movq  %rcx, %r15
    cmpq  %r15, %r13
    jb    .Lhci_no
    subq  %r15, %r13
    xorq  %r8, %r8
.Lhci_loop:
    cmpq  %r13, %r8
    ja    .Lhci_no
    gas_push r8
    leaq  (%r12,%r8,1), %rdi
    movq  %r14, %rsi
    movq  %r15, %rdx
    call  httpd_strncaseeq
    gas_pop r8
    testq %rax, %rax
    jnz   .Lhci_yes
    incq  %r8
    jmp   .Lhci_loop
.Lhci_yes:
    movq  $1, %rax
    jmp   .Lhci_ret
.Lhci_no:
    xorq  %rax, %rax
.Lhci_ret:
    gas_pop r15, r14, r13, r12
    ret

# Internal: httpd_parse_dec(rdi=str, rsi=len) -> rax
httpd_parse_dec:
    xorq  %rax, %rax
    xorq  %rcx, %rcx
.Lhpd_skip:
    cmpq  %rsi, %rcx
    jae   .Lhpd_done
    movzbl (%rdi,%rcx,1), %edx
    cmpb  $' ', %dl
    je    .Lhpd_sp
    cmpb  $'\t', %dl
    jne   .Lhpd_dig
.Lhpd_sp:
    incq  %rcx
    jmp   .Lhpd_skip
.Lhpd_dig:
    cmpq  %rsi, %rcx
    jae   .Lhpd_done
    movzbl (%rdi,%rcx,1), %edx
    cmpb  $'0', %dl
    jb    .Lhpd_done
    cmpb  $'9', %dl
    ja    .Lhpd_done
    subb  $'0', %dl
    imulq $10, %rax, %rax
    addq  %rdx, %rax
    incq  %rcx
    jmp   .Lhpd_dig
.Lhpd_done:
    ret

# Internal: httpd_write_all(rdi=fd, rsi=buf, rdx=len) -> rax=written or <0
.section .text.httpd_write_all,"ax",@progbits
httpd_write_all:
    gas_push r12, r13, r14
    movq  %rdi, %r12
    movq  %rsi, %r13
    movq  %rdx, %r14
    xorq  %rcx, %rcx
.Lhwa_loop:
    cmpq  %r14, %rcx
    jae   .Lhwa_ok
    gas_push rcx
    movq  $SYS_WRITE, %rax
    movq  %r12, %rdi
    leaq  (%r13,%rcx,1), %rsi
    movq  %r14, %rdx
    subq  %rcx, %rdx
    syscall
    gas_pop rcx
    testq %rax, %rax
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
    gas_pop r14, r13, r12
    ret

# Internal: httpd_u64_to_dec(rdi=val, rsi=buf) -> rax=len
.section .text.httpd_u64_to_dec,"ax",@progbits
httpd_u64_to_dec:
    gas_push rbx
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
    gas_pop rbx
    ret

# Internal: httpd_h2_send_frame(rdi=fd, rsi=type|(flags<<8), rdx=stream_id, rcx=payload, r8=len) -> rax
httpd_h2_send_frame:
    gas_push r12, r13, r14
    subq  $16, %rsp             # [rsp..rsp+8] = 9-byte HTTP/2 frame header

    movq  %rdi, %r12            # fd
    movq  %rcx, %r13            # payload
    movq  %r8, %r14             # len

    # 24-bit big-endian length
    movq  %r14, %rax
    shrq  $16, %rax
    movb  %al, 0(%rsp)
    movq  %r14, %rax
    shrq  $8, %rax
    movb  %al, 1(%rsp)
    movb  %r14b, 2(%rsp)

    # type & flags
    movb  %sil, 3(%rsp)
    movq  %rsi, %rax
    shrq  $8, %rax
    movb  %al, 4(%rsp)

    # 31-bit big-endian stream_id
    andq  $0x7fffffff, %rdx
    movq  %rdx, %rax
    shrq  $24, %rax
    movb  %al, 5(%rsp)
    movq  %rdx, %rax
    shrq  $16, %rax
    movb  %al, 6(%rsp)
    movq  %rdx, %rax
    shrq  $8, %rax
    movb  %al, 7(%rsp)
    movb  %dl, 8(%rsp)

    movq  %r12, %rdi
    movq  %rsp, %rsi
    movq  $9, %rdx
    call  httpd_write_all
    testq %rax, %rax
    js    .Lhsf_done

    testq %r14, %r14
    jz    .Lhsf_ok
    movq  %r12, %rdi
    movq  %r13, %rsi
    movq  %r14, %rdx
    call  httpd_write_all
    jmp   .Lhsf_done
.Lhsf_ok:
    xorq  %rax, %rax
.Lhsf_done:
    addq  $16, %rsp
    gas_pop r14, r13, r12
    ret

# Internal: httpd_send_h2_response(rdi=fd, rsi=status, rdx=ctype, rcx=body, r8=body_len, r9=stream_id) -> rax
httpd_send_h2_response:
    gas_push rbp
    movq  %rsp, %rbp
    gas_push rbx, r12, r13, r14, r15
    subq  $568, %rsp            # [rsp..511]=hpack_buf, [rsp+512..543]=dec_buf, [rsp+544]=stream_id

    movq  %rdi, %r12            # fd
    movq  %rdx, %r13            # ctype
    movq  %rcx, %r14            # body
    movq  %r8, %r15             # body_len
    movq  %r9, 544(%rsp)        # stream_id

    xorq  %rbx, %rbx            # hpack write offset

    # 1. Encode :status
    cmpq  $200, %rsi
    je    .Lh2r_200
    cmpq  $404, %rsi
    je    .Lh2r_404
    cmpq  $400, %rsi
    je    .Lh2r_400
    cmpq  $500, %rsi
    je    .Lh2r_500

    # Generic status: literal without indexing, name idx 8 (:status)
    movb  $0x08, 0(%rsp)
    movq  %rsi, %rdi
    leaq  512(%rsp), %rsi
    call  httpd_u64_to_dec
    movb  %al, 1(%rsp)
    movq  $2, %rbx
    xorq  %rcx, %rcx
.Lh2r_st_cp:
    cmpq  %rax, %rcx
    jae   .Lh2r_ctype
    movb  512(%rsp,%rcx,1), %dl
    movb  %dl, 0(%rsp,%rbx,1)
    incq  %rbx
    incq  %rcx
    jmp   .Lh2r_st_cp

.Lh2r_200:
    movb  $0x88, 0(%rsp)
    movq  $1, %rbx
    jmp   .Lh2r_ctype
.Lh2r_404:
    movb  $0x8d, 0(%rsp)
    movq  $1, %rbx
    jmp   .Lh2r_ctype
.Lh2r_400:
    movb  $0x8c, 0(%rsp)
    movq  $1, %rbx
    jmp   .Lh2r_ctype
.Lh2r_500:
    movb  $0x8e, 0(%rsp)
    movq  $1, %rbx

.Lh2r_ctype:
    # 2. Encode content-type (static idx 31 = 15 + 16 -> 0x0f, 0x10)
    movb  $0x0f, 0(%rsp,%rbx,1)
    incq  %rbx
    movb  $0x10, 0(%rsp,%rbx,1)
    incq  %rbx
    movq  %r13, %rdi
    call  mem_strlen
    cmpq  $126, %rax
    jbe   .Lh2r_ct_ok
    movq  $126, %rax
.Lh2r_ct_ok:
    movb  %al, 0(%rsp,%rbx,1)
    incq  %rbx
    xorq  %rcx, %rcx
.Lh2r_ct_cp:
    cmpq  %rax, %rcx
    jae   .Lh2r_clen
    movb  (%r13,%rcx,1), %dl
    movb  %dl, 0(%rsp,%rbx,1)
    incq  %rbx
    incq  %rcx
    jmp   .Lh2r_ct_cp

.Lh2r_clen:
    # 3. Encode content-length (static idx 28 = 15 + 13 -> 0x0f, 0x0d)
    movb  $0x0f, 0(%rsp,%rbx,1)
    incq  %rbx
    movb  $0x0d, 0(%rsp,%rbx,1)
    incq  %rbx
    movq  %r15, %rdi
    leaq  512(%rsp), %rsi
    call  httpd_u64_to_dec
    movb  %al, 0(%rsp,%rbx,1)
    incq  %rbx
    xorq  %rcx, %rcx
.Lh2r_cl_cp:
    cmpq  %rax, %rcx
    jae   .Lh2r_send_hdr
    movb  512(%rsp,%rcx,1), %dl
    movb  %dl, 0(%rsp,%rbx,1)
    incq  %rbx
    incq  %rcx
    jmp   .Lh2r_cl_cp

.Lh2r_send_hdr:
    # Send HEADERS frame (END_HEADERS, plus END_STREAM if body_len == 0)
    movq  $(H2_FRAME_HEADERS | (H2_FLAG_END_HEADERS << 8)), %rsi
    testq %r15, %r15
    jnz   .Lh2r_do_hdr
    movq  $(H2_FRAME_HEADERS | ((H2_FLAG_END_HEADERS | H2_FLAG_END_STREAM) << 8)), %rsi
.Lh2r_do_hdr:
    movq  %r12, %rdi
    movq  544(%rsp), %rdx
    movq  %rsp, %rcx
    movq  %rbx, %r8
    call  httpd_h2_send_frame

    # Send DATA frame(s) if body_len > 0
    testq %r15, %r15
    jz    .Lh2r_done
    movq  %r14, %rbx            # cur body ptr
    movq  %r15, %r13            # remaining
.Lh2r_data_loop:
    testq %r13, %r13
    jz    .Lh2r_done
    movq  %r13, %r8
    cmpq  $H2_MAX_FRAME_SIZE, %r8
    jbe   .Lh2r_data_last
    movq  $H2_MAX_FRAME_SIZE, %r8
    movq  $H2_FRAME_DATA, %rsi
    jmp   .Lh2r_data_send
.Lh2r_data_last:
    movq  $(H2_FRAME_DATA | (H2_FLAG_END_STREAM << 8)), %rsi
.Lh2r_data_send:
    gas_push r8
    movq  %r12, %rdi
    movq  552(%rsp), %rdx       # 544 + 8
    movq  %rbx, %rcx
    call  httpd_h2_send_frame
    gas_pop r8
    addq  %r8, %rbx
    subq  %r8, %r13
    jmp   .Lh2r_data_loop

.Lh2r_done:
    movq  %r15, %rax
    addq  $568, %rsp
    gas_pop r15, r14, r13, r12, rbx, rbp
    ret

.globl httpd_send_response, httpd_create, httpd_set_handler, httpd_stop, httpd_step
.globl httpd_serve, httpd_destroy

# httpd_send_response(rdi=fd, rsi=status, rdx=ctype, rcx=body, r8=body_len) -> rax
.gas_comdat httpd_send_response
httpd_send_response:
    gas_push rbp
    movq  %rsp, %rbp
    gas_push rbx, r12, r13, r14, r15
    subq  $40, %rsp             # [rsp..rsp+31] = dec buf

    movq  %rdi, %r12            # fd
    movq  %rdx, %r13            # ctype
    movq  %rcx, %r14            # body
    movq  %r8, %r15             # body_len
    xorq  %rbx, %rbx            # keepalive flag (default 0)

    testq %r13, %r13
    jnz   .Lhsr_chk_ctx
    leaq  hd_def_ctype(%rip), %r13

.Lhsr_chk_ctx:
    cmpq  $1, hd_cur_active(%rip)
    jne   .Lhsr_st
    cmpq  %r12, hd_cur_fd(%rip)
    jne   .Lhsr_st
    cmpq  $PROTO_HTTP2, hd_cur_proto(%rip)
    jne   .Lhsr_h1_ka

    # Active HTTP/2 stream -> encode as HTTP/2 HEADERS + DATA frames
    movq  %r12, %rdi
    # rsi still has status
    movq  %r13, %rdx
    movq  %r14, %rcx
    movq  %r15, %r8
    movq  hd_cur_stream_id(%rip), %r9
    call  httpd_send_h2_response
    jmp   .Lhsr_ret

.Lhsr_h1_ka:
    movq  hd_cur_keepalive(%rip), %rbx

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
    call  mem_strlen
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

    # Write Connection header (keep-alive vs close)
    movq  %r12, %rdi
    testq %rbx, %rbx
    jnz   .Lhsr_ka_end
    leaq  hd_hdr_end_close(%rip), %rsi
    movq  $hd_hdr_end_close_len, %rdx
    jmp   .Lhsr_wr_end
.Lhsr_ka_end:
    leaq  hd_hdr_end_ka(%rip), %rsi
    movq  $hd_hdr_end_ka_len, %rdx
.Lhsr_wr_end:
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
.Lhsr_ret:
    addq  $40, %rsp
    gas_pop r15, r14, r13, r12, rbx, rbp
    ret

# Internal: httpd_hpack_dec_int(rdi=ptr, rsi=end, rdx=prefix_bits) -> rax=val (or -1), rdx=new_ptr
httpd_hpack_dec_int:
    cmpq  %rsi, %rdi
    jae   .Lhdi_err
    movq  %rdx, %rcx
    movq  $1, %r8
    shlq  %cl, %r8
    decq  %r8                   # mask = (1 << prefix_bits) - 1

    movzbl (%rdi), %eax
    incq  %rdi
    andq  %r8, %rax
    cmpq  %r8, %rax
    jb    .Lhdi_ok

    xorq  %rcx, %rcx            # shift = 0
.Lhdi_loop:
    cmpq  %rsi, %rdi
    jae   .Lhdi_err
    cmpq  $56, %rcx
    jae   .Lhdi_err
    movzbl (%rdi), %r9d
    incq  %rdi
    movq  %r9, %r10
    andq  $0x7f, %r10
    shlq  %cl, %r10
    addq  %r10, %rax
    addq  $7, %rcx
    testb $0x80, %r9b
    jnz   .Lhdi_loop

.Lhdi_ok:
    movq  %rdi, %rdx
    ret
.Lhdi_err:
    movq  $-1, %rax
    movq  %rdi, %rdx
    ret

# Internal: httpd_hpack_huff_dec(rdi=src, rsi=src_len, rdx=dst, rcx=dst_cap) -> rax=out_len
httpd_hpack_huff_dec:
    gas_push rbx, r12, r13, r14, r15

    movq  %rdi, %r12            # src
    movq  %rsi, %r13
    shlq  $3, %r13              # total_bits = src_len * 8
    movq  %rdx, %r14            # dst
    movq  %rcx, %r15            # dst_cap
    testq %r15, %r15
    jz    .Lhhd_zero
    decq  %r15                  # reserve 1 byte for NUL

    xorq  %r8, %r8              # bit_pos = 0
    xorq  %rbx, %rbx            # out_len = 0

.Lhhd_sym:
    cmpq  %r13, %r8
    jae   .Lhhd_done
    xorq  %r9, %r9              # code = 0
    xorq  %r10, %r10            # first_code = 0
    xorq  %r11, %r11            # sym_idx = 0
    movq  $1, %rdx              # blen = 1

.Lhhd_blen:
    cmpq  $30, %rdx
    ja    .Lhhd_done
    cmpq  %r13, %r8
    jae   .Lhhd_done            # EOS padding reached

    # Read next bit at bit_pos (%r8)
    movq  %r8, %rax
    shrq  $3, %rax
    movzbl (%r12,%rax,1), %eax
    movq  $7, %rcx
    movq  %r8, %rsi
    andq  $7, %rsi
    subq  %rsi, %rcx
    shrq  %cl, %rax
    andq  $1, %rax
    incq  %r8

    shlq  $1, %r9
    orq   %rax, %r9

    leaq  hd_huff_counts(%rip), %rsi
    movzbl (%rsi,%rdx,1), %ecx  # count = hd_huff_counts[blen]
    movq  %r9, %rax
    subq  %r10, %rax            # code - first_code
    cmpq  %rcx, %rax
    jb    .Lhhd_found

    addq  %rcx, %r10
    shlq  $1, %r10              # first_code = (first_code + count) << 1
    addq  %rcx, %r11            # sym_idx += count
    incq  %rdx
    jmp   .Lhhd_blen

.Lhhd_found:
    addq  %r11, %rax
    leaq  hd_huff_syms(%rip), %rsi
    movzbl (%rsi,%rax,1), %eax
    cmpq  %r15, %rbx
    jae   .Lhhd_sym
    movb  %al, (%r14,%rbx,1)
    incq  %rbx
    jmp   .Lhhd_sym

.Lhhd_done:
    movb  $0, (%r14,%rbx,1)
    movq  %rbx, %rax
    jmp   .Lhhd_ret
.Lhhd_zero:
    xorq  %rax, %rax
.Lhhd_ret:
    gas_pop r15, r14, r13, r12, rbx
    ret

# Internal: httpd_hpack_dec_str(rdi=ptr, rsi=end, rdx=dst, rcx=dst_cap) -> rax=len (or -1), rdx=new_ptr
httpd_hpack_dec_str:
    gas_push rbx, r12, r13, r14, r15

    movq  %rsi, %r12            # end
    movq  %rdx, %r13            # dst
    movq  %rcx, %r14            # dst_cap
    cmpq  %r12, %rdi
    jae   .Lhds_err

    movzbl (%rdi), %ebx
    andq  $0x80, %rbx           # H flag

    movq  $7, %rdx
    call  httpd_hpack_dec_int   # rax=slen, rdx=data_ptr
    testq %rax, %rax
    js    .Lhds_err
    movq  %rax, %r15            # slen
    movq  %rdx, %rdi            # data_ptr

    # Check data_ptr + slen <= end
    leaq  (%rdi,%r15,1), %rax
    cmpq  %r12, %rax
    ja    .Lhds_err
    movq  %rax, %r12            # save next_ptr in r12

    testq %rbx, %rbx
    jnz   .Lhds_huff

    # Raw string copy
    movq  %r15, %rax
    testq %r14, %r14
    jz    .Lhds_raw_done
    leaq  -1(%r14), %rcx
    cmpq  %rcx, %rax
    jbe   .Lhds_raw_cp
    movq  %rcx, %rax
.Lhds_raw_cp:
    xorq  %rcx, %rcx
.Lhds_raw_loop:
    cmpq  %rax, %rcx
    jae   .Lhds_raw_term
    movb  (%rdi,%rcx,1), %dl
    movb  %dl, (%r13,%rcx,1)
    incq  %rcx
    jmp   .Lhds_raw_loop
.Lhds_raw_term:
    movb  $0, (%r13,%rax,1)
.Lhds_raw_done:
    movq  %r12, %rdx
    jmp   .Lhds_ret

.Lhds_huff:
    movq  %r15, %rsi
    movq  %r13, %rdx
    movq  %r14, %rcx
    call  httpd_hpack_huff_dec
    movq  %r12, %rdx
    jmp   .Lhds_ret

.Lhds_err:
    movq  $-1, %rax
    movq  %rdi, %rdx
.Lhds_ret:
    gas_pop r15, r14, r13, r12, rbx
    ret

# Internal: httpd_hpack_parse_headers(rdi=block, rsi=len, rdx=method_buf, rcx=path_buf)
httpd_hpack_parse_headers:
    gas_push rbp
    movq  %rsp, %rbp
    gas_push rbx, r12, r13, r14, r15
    subq  $1112, %rsp           # [rsp..63]=name_buf, [rsp+64..1087]=val_buf

    movq  %rdi, %r12            # ptr
    leaq  (%rdi,%rsi,1), %r13   # end
    movq  %rdx, %r14            # method_buf (32B)
    movq  %rcx, %r15            # path_buf (1024B)

    # Defaults: GET /
    movq  %r14, %rdi
    leaq  hd_s_get(%rip), %rsi
    movq  $32, %rdx
    call  httpd_copy_cstr

    movq  %r15, %rdi
    leaq  hd_s_slash(%rip), %rsi
    movq  $1024, %rdx
    call  httpd_copy_cstr

.Lhph_loop:
    cmpq  %r13, %r12
    jae   .Lhph_done
    movzbl (%r12), %ebx

    # 1. Indexed Header Field: 1xxxxxxx
    testb $0x80, %bl
    jz    .Lhph_not_idx
    movq  %r12, %rdi
    movq  %r13, %rsi
    movq  $7, %rdx
    call  httpd_hpack_dec_int
    testq %rax, %rax
    js    .Lhph_done
    movq  %rdx, %r12

    cmpq  $2, %rax
    je    .Lhph_i_get
    cmpq  $3, %rax
    je    .Lhph_i_post
    cmpq  $4, %rax
    je    .Lhph_i_slash
    cmpq  $5, %rax
    je    .Lhph_i_index
    jmp   .Lhph_loop

.Lhph_i_get:
    movq  %r14, %rdi
    leaq  hd_s_get(%rip), %rsi
    movq  $32, %rdx
    call  httpd_copy_cstr
    jmp   .Lhph_loop
.Lhph_i_post:
    movq  %r14, %rdi
    leaq  hd_s_post(%rip), %rsi
    movq  $32, %rdx
    call  httpd_copy_cstr
    jmp   .Lhph_loop
.Lhph_i_slash:
    movq  %r15, %rdi
    leaq  hd_s_slash(%rip), %rsi
    movq  $1024, %rdx
    call  httpd_copy_cstr
    jmp   .Lhph_loop
.Lhph_i_index:
    movq  %r15, %rdi
    leaq  hd_s_index(%rip), %rsi
    movq  $1024, %rdx
    call  httpd_copy_cstr
    jmp   .Lhph_loop

.Lhph_not_idx:
    # 2. Dynamic Table Size Update: 001xxxxx
    movl  %ebx, %eax
    andl  $0xe0, %eax
    cmpl  $0x20, %eax
    jne   .Lhph_lit
    movq  %r12, %rdi
    movq  %r13, %rsi
    movq  $5, %rdx
    call  httpd_hpack_dec_int
    testq %rax, %rax
    js    .Lhph_done
    movq  %rdx, %r12
    jmp   .Lhph_loop

.Lhph_lit:
    # 3. Literal Header Field: 01xxxxxx (6-bit) or 0000/0001xxxx (4-bit)
    movq  $4, %rdx
    movl  %ebx, %eax
    andl  $0xc0, %eax
    cmpl  $0x40, %eax
    jne   .Lhph_lit_dec
    movq  $6, %rdx
.Lhph_lit_dec:
    movq  %r12, %rdi
    movq  %r13, %rsi
    call  httpd_hpack_dec_int   # rax=name_idx, rdx=new_ptr
    testq %rax, %rax
    js    .Lhph_done
    movq  %rax, %rbx            # name_idx
    movq  %rdx, %r12

    testq %rbx, %rbx
    jnz   .Lhph_lit_val

    # name_idx == 0: decode literal name into [rsp..63]
    movq  %r12, %rdi
    movq  %r13, %rsi
    movq  %rsp, %rdx
    movq  $64, %rcx
    call  httpd_hpack_dec_str
    testq %rax, %rax
    js    .Lhph_done
    movq  %rdx, %r12

.Lhph_lit_val:
    # Decode value into [rsp+64..1087]
    movq  %r12, %rdi
    movq  %r13, %rsi
    leaq  64(%rsp), %rdx
    movq  $1024, %rcx
    call  httpd_hpack_dec_str
    testq %rax, %rax
    js    .Lhph_done
    movq  %rdx, %r12

    testq %rbx, %rbx
    jz    .Lhph_chk_name
    cmpq  $2, %rbx
    je    .Lhph_set_m
    cmpq  $3, %rbx
    je    .Lhph_set_m
    cmpq  $4, %rbx
    je    .Lhph_set_p
    cmpq  $5, %rbx
    je    .Lhph_set_p
    jmp   .Lhph_loop

.Lhph_chk_name:
    movq  %rsp, %rdi
    leaq  hd_s_pmethod(%rip), %rsi
    call  httpd_streq
    testq %rax, %rax
    jnz   .Lhph_set_m

    movq  %rsp, %rdi
    leaq  hd_s_ppath(%rip), %rsi
    call  httpd_streq
    testq %rax, %rax
    jnz   .Lhph_set_p
    jmp   .Lhph_loop

.Lhph_set_m:
    movq  %r14, %rdi
    leaq  64(%rsp), %rsi
    movq  $32, %rdx
    call  httpd_copy_cstr
    jmp   .Lhph_loop

.Lhph_set_p:
    movq  %r15, %rdi
    leaq  64(%rsp), %rsi
    movq  $1024, %rdx
    call  httpd_copy_cstr
    jmp   .Lhph_loop

.Lhph_done:
    addq  $1112, %rsp
    gas_pop r15, r14, r13, r12, rbx, rbp
    ret

# Internal: httpd_conn_read_more(rdi=fd, rsi=buf, rdx=len_ptr, rcx=cap) -> rax (>0 bytes, 0 EOF, <0 err)
httpd_conn_read_more:
    gas_push r12, r13, r14, r15
    movq  %rdi, %r12            # fd
    movq  %rsi, %r13            # buf
    movq  %rdx, %r14            # len_ptr
    movq  %rcx, %r15            # cap

.Lcrm_try:
    movq  (%r14), %rcx
    movq  %r15, %rdx
    subq  %rcx, %rdx
    jbe   .Lcrm_full
    movq  $SYS_READ, %rax
    movq  %r12, %rdi
    leaq  (%r13,%rcx,1), %rsi
    syscall
    testq %rax, %rax
    jg    .Lcrm_got
    cmpq  $EAGAIN_NEG, %rax
    jne   .Lcrm_ret
    xorq  %rdi, %rdi
    call  coro_yield
    jmp   .Lcrm_try

.Lcrm_got:
    addq  %rax, (%r14)
    jmp   .Lcrm_ret
.Lcrm_full:
    xorq  %rax, %rax
.Lcrm_ret:
    gas_pop r15, r14, r13, r12
    ret

# Internal: httpd_conn_read_exact(rdi=fd, rsi=buf, rdx=len_ptr, rcx=cap, r8=needed) -> rax (0 ok, -1 eof/err)
httpd_conn_read_exact:
    gas_push r12, r13, r14, r15, rbx
    movq  %rdi, %r12
    movq  %rsi, %r13
    movq  %rdx, %r14
    movq  %rcx, %r15
    movq  %r8, %rbx

.Lcre_loop:
    cmpq  %rbx, (%r14)
    jae   .Lcre_ok
    movq  %r12, %rdi
    movq  %r13, %rsi
    movq  %r14, %rdx
    movq  %r15, %rcx
    call  httpd_conn_read_more
    testq %rax, %rax
    jg    .Lcre_loop
    movq  $-1, %rax
    jmp   .Lcre_ret
.Lcre_ok:
    xorq  %rax, %rax
.Lcre_ret:
    gas_pop rbx, r15, r14, r13, r12
    ret

# Internal: httpd_conn_consume(rdi=buf, rsi=len_ptr, rdx=n)
httpd_conn_consume:
    movq  (%rsi), %rax
    cmpq  %rax, %rdx
    jae   .Lhco_clear
    subq  %rdx, %rax            # rem = buf_len - n
    movq  %rax, (%rsi)
    xorq  %rcx, %rcx
.Lhco_loop:
    cmpq  %rax, %rcx
    jae   .Lhco_done
    movb  (%rdi,%rdx,1), %r8b
    movb  %r8b, (%rdi,%rcx,1)
    incq  %rcx
    incq  %rdx
    jmp   .Lhco_loop
.Lhco_clear:
    movq  $0, (%rsi)
.Lhco_done:
    ret

# Internal: httpd_dispatch_req(rdi=srv, rsi=client_fd, rdx=req_ptr, rcx=keepalive)
httpd_dispatch_req:
    gas_push r12, r13, r14
    movq  %rdi, %r12            # srv
    movq  %rsi, %r13            # client_fd
    movq  %rdx, %r14            # req_ptr

    movq  $1, hd_cur_active(%rip)
    movq  %r13, hd_cur_fd(%rip)
    movq  REQ_PROTO(%r14), %rax
    movq  %rax, hd_cur_proto(%rip)
    movq  %rcx, hd_cur_keepalive(%rip)
    movq  REQ_STREAM_ID(%r14), %rax
    movq  %rax, hd_cur_stream_id(%rip)

    movq  SRV_HANDLER(%r12), %rax
    testq %rax, %rax
    jz    .Lhdr_default
    movq  %r14, %rdi
    movq  %r13, %rsi
    movq  SRV_CTX(%r12), %rdx
    call  *%rax
    jmp   .Lhdr_clear

.Lhdr_default:
    movq  %r13, %rdi
    movq  $200, %rsi
    leaq  hd_def_ctype(%rip), %rdx
    leaq  hd_def_body(%rip), %rcx
    movq  $hd_def_body_len, %r8
    call  httpd_send_response

.Lhdr_clear:
    movq  $0, hd_cur_active(%rip)
    gas_pop r14, r13, r12
    ret

# Coroutine worker: httpd_conn_worker(rdi=conn_slot)
# Supports HTTP/1.0, HTTP/1.1 Keep-Alive, HTTP/1.1 Upgrade: h2c, and HTTP/2 Prior Knowledge (h2c).
.section .text.httpd_conn_worker,"ax",@progbits
httpd_conn_worker:
    gas_push rbp
    movq  %rsp, %rbp
    gas_push rbx, r12, r13, r14, r15
    subq  $WK_FRAME_SIZE, %rsp

    movq  %rdi, %r12            # conn_slot
    movq  CONN_FD(%r12), %r13   # client_fd
    movq  CONN_SRV(%r12), %r14  # server
    movq  $0, WK_BUF_LEN(%rsp)
    movq  $0, WK_PEND_SID(%rsp)
    movq  $0, WK_PEND_BLEN(%rsp)

    # Read initial bytes to detect HTTP/2 prior knowledge ("PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n")
.Lhcw_detect:
    cmpq  $4, WK_BUF_LEN(%rsp)
    jae   .Lhcw_chk_pri
    movq  %r13, %rdi
    leaq  WK_READ_BUF(%rsp), %rsi
    leaq  WK_BUF_LEN(%rsp), %rdx
    movq  $WK_READ_CAP, %rcx
    call  httpd_conn_read_more
    testq %rax, %rax
    jg    .Lhcw_detect
    cmpq  $0, WK_BUF_LEN(%rsp)
    je    .Lhcw_done
    jmp   .Lhcw_h1_loop

.Lhcw_chk_pri:
    cmpl  $0x20495250, WK_READ_BUF(%rsp)  # "PRI "
    jne   .Lhcw_h1_loop

    # Read full 24-byte HTTP/2 client connection preface
    movq  %r13, %rdi
    leaq  WK_READ_BUF(%rsp), %rsi
    leaq  WK_BUF_LEN(%rsp), %rdx
    movq  $WK_READ_CAP, %rcx
    movq  $hd_h2_preface_len, %r8
    call  httpd_conn_read_exact
    testq %rax, %rax
    js    .Lhcw_done

    leaq  WK_READ_BUF(%rsp), %rdi
    leaq  hd_h2_preface(%rip), %rsi
    movq  $hd_h2_preface_len, %rdx
    call  httpd_memeq
    testq %rax, %rax
    jz    .Lhcw_done

    # Consume preface and send server initial SETTINGS
    leaq  WK_READ_BUF(%rsp), %rdi
    leaq  WK_BUF_LEN(%rsp), %rsi
    movq  $hd_h2_preface_len, %rdx
    call  httpd_conn_consume

    movq  %r13, %rdi
    leaq  hd_h2_srv_settings(%rip), %rsi
    movq  $hd_h2_srv_settings_len, %rdx
    call  httpd_write_all
    jmp   .Lhcw_h2_loop

    # ==================== HTTP/1.x Keep-Alive Loop ====================
.Lhcw_h1_loop:
    cmpq  $0, SRV_RUNNING(%r14)
    je    .Lhcw_done

    # Ensure we have at least 1 byte for the next request
    cmpq  $0, WK_BUF_LEN(%rsp)
    ja    .Lhcw_h1_scan
    movq  %r13, %rdi
    leaq  WK_READ_BUF(%rsp), %rsi
    leaq  WK_BUF_LEN(%rsp), %rdx
    movq  $WK_READ_CAP, %rcx
    call  httpd_conn_read_more
    testq %rax, %rax
    jle   .Lhcw_done

    # Scan for "\r\n\r\n" (or "\n\n") header terminator
.Lhcw_h1_scan:
    movq  WK_BUF_LEN(%rsp), %r15
    xorq  %rcx, %rcx
.Lhcw_scan_loop:
    leaq  3(%rcx), %rax
    cmpq  %r15, %rax
    jae   .Lhcw_scan_lf2
    cmpl  $0x0a0d0a0d, WK_READ_BUF(%rsp,%rcx,1)
    jne   .Lhcw_scan_next
    leaq  4(%rcx), %rax
    movq  %rax, WK_HDR_END(%rsp)
    jmp   .Lhcw_h1_parse
.Lhcw_scan_lf2:
    leaq  1(%rcx), %rax
    cmpq  %r15, %rax
    jae   .Lhcw_need_hdr
    cmpw  $0x0a0a, WK_READ_BUF(%rsp,%rcx,1)
    jne   .Lhcw_scan_next
    leaq  2(%rcx), %rax
    movq  %rax, WK_HDR_END(%rsp)
    jmp   .Lhcw_h1_parse
.Lhcw_scan_next:
    incq  %rcx
    jmp   .Lhcw_scan_loop

.Lhcw_need_hdr:
    cmpq  $(WK_READ_CAP - 1), %r15
    jae   .Lhcw_h1_hdr_eof
    movq  %r13, %rdi
    leaq  WK_READ_BUF(%rsp), %rsi
    leaq  WK_BUF_LEN(%rsp), %rdx
    movq  $WK_READ_CAP, %rcx
    call  httpd_conn_read_more
    testq %rax, %rax
    jg    .Lhcw_h1_scan
.Lhcw_h1_hdr_eof:
    movq  WK_BUF_LEN(%rsp), %rax
    testq %rax, %rax
    jz    .Lhcw_done
    movq  %rax, WK_HDR_END(%rsp)

.Lhcw_h1_parse:
    # Initialize per-request flags
    movq  $PROTO_HTTP11, WK_PROTO(%rsp)
    movq  $1, WK_KEEPALIVE(%rsp)
    movq  $0, WK_WANTS_H2C(%rsp)
    movq  $0, WK_HAS_H2SET(%rsp)
    movq  $0, WK_CONTENT_LEN(%rsp)

    leaq  WK_READ_BUF(%rsp), %rbx
    movq  WK_HDR_END(%rsp), %r15

    # Parse METHOD into WK_METHOD_BUF
    xorq  %rcx, %rcx            # read pos
    xorq  %rdx, %rdx            # write pos
.Lhcw_pm_loop:
    cmpq  %r15, %rcx
    jae   .Lhcw_pm_end
    movzbl (%rbx,%rcx,1), %eax
    cmpb  $' ', %al
    je    .Lhcw_pm_sp
    cmpb  $'\r', %al
    je    .Lhcw_pm_end
    cmpb  $'\n', %al
    je    .Lhcw_pm_end
    cmpq  $31, %rdx
    jae   .Lhcw_pm_skip
    movb  %al, WK_METHOD_BUF(%rsp,%rdx,1)
    incq  %rdx
.Lhcw_pm_skip:
    incq  %rcx
    jmp   .Lhcw_pm_loop
.Lhcw_pm_sp:
    incq  %rcx
.Lhcw_pm_end:
    movb  $0, WK_METHOD_BUF(%rsp,%rdx,1)

    # Parse PATH into WK_PATH_BUF
    xorq  %rdx, %rdx
.Lhcw_pp_loop:
    cmpq  %r15, %rcx
    jae   .Lhcw_pp_end
    movzbl (%rbx,%rcx,1), %eax
    cmpb  $' ', %al
    je    .Lhcw_pp_sp
    cmpb  $'\r', %al
    je    .Lhcw_pp_end
    cmpb  $'\n', %al
    je    .Lhcw_pp_end
    cmpq  $1023, %rdx
    jae   .Lhcw_pp_skip
    movb  %al, WK_PATH_BUF(%rsp,%rdx,1)
    incq  %rdx
.Lhcw_pp_skip:
    incq  %rcx
    jmp   .Lhcw_pp_loop
.Lhcw_pp_sp:
    incq  %rcx
.Lhcw_pp_end:
    movb  $0, WK_PATH_BUF(%rsp,%rdx,1)

    # Check HTTP/1.0 version
    leaq  8(%rcx), %rax
    cmpq  %r15, %rax
    ja    .Lhcw_skip_rl
    gas_push rcx
    leaq  (%rbx,%rcx,1), %rdi
    leaq  hd_s_http10(%rip), %rsi
    movq  $8, %rdx
    call  httpd_memeq
    gas_pop rcx
    testq %rax, %rax
    jz    .Lhcw_skip_rl
    movq  $PROTO_HTTP10, WK_PROTO(%rsp)
    movq  $0, WK_KEEPALIVE(%rsp)

    # Advance past request line '\n'
.Lhcw_skip_rl:
    cmpq  %r15, %rcx
    jae   .Lhcw_hdrs_done
    movzbl (%rbx,%rcx,1), %eax
    incq  %rcx
    cmpb  $'\n', %al
    jne   .Lhcw_skip_rl

    # Scan each header line: [rcx .. line_end)
.Lhcw_hdr_line:
    cmpq  %r15, %rcx
    jae   .Lhcw_hdrs_done
    movq  %rcx, %r8             # line_start
.Lhcw_find_eol:
    cmpq  %r15, %rcx
    jae   .Lhcw_eol_found
    cmpb  $'\n', (%rbx,%rcx,1)
    je    .Lhcw_eol_nl
    incq  %rcx
    jmp   .Lhcw_find_eol
.Lhcw_eol_nl:
    movq  %rcx, %r9             # line_end (at '\n')
    incq  %rcx                  # next line start
    jmp   .Lhcw_chk_line
.Lhcw_eol_found:
    movq  %rcx, %r9
.Lhcw_chk_line:
    # Trim trailing '\r'
    cmpq  %r8, %r9
    jbe   .Lhcw_hdr_line
    cmpb  $'\r', -1(%rbx,%r9,1)
    jne   .Lhcw_line_len
    decq  %r9
.Lhcw_line_len:
    movq  %r9, %r10
    subq  %r8, %r10             # line_len
    jz    .Lhcw_hdrs_done       # blank line -> end of headers

    # Save line_start(%r8), line_end(%r9), next_pos(%rcx) across helper calls
    gas_push rcx, r8, r9

    # Check "content-length:" (15 bytes)
    cmpq  $15, %r10
    jb    .Lhcw_chk_conn
    leaq  (%rbx,%r8,1), %rdi
    leaq  hd_s_clen(%rip), %rsi
    movq  $15, %rdx
    call  httpd_strncaseeq
    testq %rax, %rax
    jz    .Lhcw_chk_conn
    movq  8(%rsp), %r8
    movq  0(%rsp), %r9
    leaq  15(%rbx,%r8,1), %rdi
    movq  %r9, %rsi
    subq  %r8, %rsi
    subq  $15, %rsi
    call  httpd_parse_dec
    movq  %rax, WK_CONTENT_LEN+24(%rsp)  # +24 for 3 pushes
    jmp   .Lhcw_hdr_next

.Lhcw_chk_conn:
    movq  8(%rsp), %r8
    movq  0(%rsp), %r9
    movq  %r9, %r10
    subq  %r8, %r10
    cmpq  $11, %r10
    jb    .Lhcw_chk_upg
    leaq  (%rbx,%r8,1), %rdi
    leaq  hd_s_conn(%rip), %rsi
    movq  $11, %rdx
    call  httpd_strncaseeq
    testq %rax, %rax
    jz    .Lhcw_chk_upg

    # Check "close" in Connection value
    movq  8(%rsp), %r8
    movq  0(%rsp), %r9
    leaq  11(%rbx,%r8,1), %rdi
    movq  %r9, %rsi
    subq  %r8, %rsi
    subq  $11, %rsi
    leaq  hd_s_close(%rip), %rdx
    movq  $5, %rcx
    call  httpd_contains_ci
    testq %rax, %rax
    jz    .Lhcw_conn_ka
    movq  $0, WK_KEEPALIVE+24(%rsp)
    jmp   .Lhcw_hdr_next

.Lhcw_conn_ka:
    movq  8(%rsp), %r8
    movq  0(%rsp), %r9
    leaq  11(%rbx,%r8,1), %rdi
    movq  %r9, %rsi
    subq  %r8, %rsi
    subq  $11, %rsi
    leaq  hd_s_keepalive(%rip), %rdx
    movq  $10, %rcx
    call  httpd_contains_ci
    testq %rax, %rax
    jz    .Lhcw_hdr_next
    movq  $1, WK_KEEPALIVE+24(%rsp)
    jmp   .Lhcw_hdr_next

.Lhcw_chk_upg:
    movq  8(%rsp), %r8
    movq  0(%rsp), %r9
    movq  %r9, %r10
    subq  %r8, %r10
    cmpq  $8, %r10
    jb    .Lhcw_chk_h2set
    leaq  (%rbx,%r8,1), %rdi
    leaq  hd_s_upgrade(%rip), %rsi
    movq  $8, %rdx
    call  httpd_strncaseeq
    testq %rax, %rax
    jz    .Lhcw_chk_h2set
    movq  8(%rsp), %r8
    movq  0(%rsp), %r9
    leaq  8(%rbx,%r8,1), %rdi
    movq  %r9, %rsi
    subq  %r8, %rsi
    subq  $8, %rsi
    leaq  hd_s_h2c(%rip), %rdx
    movq  $3, %rcx
    call  httpd_contains_ci
    testq %rax, %rax
    jz    .Lhcw_hdr_next
    movq  $1, WK_WANTS_H2C+24(%rsp)
    jmp   .Lhcw_hdr_next

.Lhcw_chk_h2set:
    movq  8(%rsp), %r8
    movq  0(%rsp), %r9
    movq  %r9, %r10
    subq  %r8, %r10
    cmpq  $15, %r10
    jb    .Lhcw_hdr_next
    leaq  (%rbx,%r8,1), %rdi
    leaq  hd_s_h2set(%rip), %rsi
    movq  $15, %rdx
    call  httpd_strncaseeq
    testq %rax, %rax
    jz    .Lhcw_hdr_next
    movq  $1, WK_HAS_H2SET+24(%rsp)

.Lhcw_hdr_next:
    gas_pop r9, r8, rcx
    jmp   .Lhcw_hdr_line

.Lhcw_hdrs_done:
    # Read request body if Content-Length > 0
    movq  WK_HDR_END(%rsp), %r15
    movq  WK_CONTENT_LEN(%rsp), %rax
    testq %rax, %rax
    jz    .Lhcw_h1_ready
    addq  %rax, %r15
    cmpq  $WK_READ_CAP, %r15
    jbe   .Lhcw_rd_body
    movq  $WK_READ_CAP, %r15
.Lhcw_rd_body:
    movq  %r13, %rdi
    leaq  WK_READ_BUF(%rsp), %rsi
    leaq  WK_BUF_LEN(%rsp), %rdx
    movq  $WK_READ_CAP, %rcx
    movq  %r15, %r8
    call  httpd_conn_read_exact

.Lhcw_h1_ready:
    # Populate HttpdRequest
    leaq  WK_METHOD_BUF(%rsp), %rax
    movq  %rax, WK_REQ+REQ_METHOD(%rsp)
    leaq  WK_PATH_BUF(%rsp), %rax
    movq  %rax, WK_REQ+REQ_PATH(%rsp)
    leaq  WK_READ_BUF(%rsp), %rax
    movq  %rax, WK_REQ+REQ_RAW(%rsp)
    movq  %r15, WK_REQ+REQ_RAW_LEN(%rsp)

    # Check HTTP/1.1 Upgrade: h2c (RFC 9113 §3.2)
    cmpq  $PROTO_HTTP11, WK_PROTO(%rsp)
    jne   .Lhcw_h1_dispatch
    cmpq  $1, WK_WANTS_H2C(%rsp)
    jne   .Lhcw_h1_dispatch
    cmpq  $1, WK_HAS_H2SET(%rsp)
    jne   .Lhcw_h1_dispatch

    # Send 101 Switching Protocols + server initial SETTINGS
    movq  %r13, %rdi
    leaq  hd_http_101(%rip), %rsi
    movq  $hd_http_101_len, %rdx
    call  httpd_write_all

    movq  %r13, %rdi
    leaq  hd_h2_srv_settings(%rip), %rsi
    movq  $hd_h2_srv_settings_len, %rdx
    call  httpd_write_all

    # Dispatch upgraded request as HTTP/2 Stream 1
    movq  $PROTO_HTTP2, WK_REQ+REQ_PROTO(%rsp)
    movq  $1, WK_REQ+REQ_STREAM_ID(%rsp)
    movq  %r14, %rdi
    movq  %r13, %rsi
    leaq  WK_REQ(%rsp), %rdx
    xorq  %rcx, %rcx
    call  httpd_dispatch_req

    # Consume HTTP/1.1 request bytes
    leaq  WK_READ_BUF(%rsp), %rdi
    leaq  WK_BUF_LEN(%rsp), %rsi
    movq  %r15, %rdx
    call  httpd_conn_consume

    cmpq  $0, SRV_RUNNING(%r14)
    je    .Lhcw_done

    # Read 24-byte client HTTP/2 connection preface after upgrade
    movq  %r13, %rdi
    leaq  WK_READ_BUF(%rsp), %rsi
    leaq  WK_BUF_LEN(%rsp), %rdx
    movq  $WK_READ_CAP, %rcx
    movq  $hd_h2_preface_len, %r8
    call  httpd_conn_read_exact
    testq %rax, %rax
    js    .Lhcw_done

    leaq  WK_READ_BUF(%rsp), %rdi
    leaq  hd_h2_preface(%rip), %rsi
    movq  $hd_h2_preface_len, %rdx
    call  httpd_memeq
    testq %rax, %rax
    jz    .Lhcw_done

    leaq  WK_READ_BUF(%rsp), %rdi
    leaq  WK_BUF_LEN(%rsp), %rsi
    movq  $hd_h2_preface_len, %rdx
    call  httpd_conn_consume
    jmp   .Lhcw_h2_loop

.Lhcw_h1_dispatch:
    movq  WK_PROTO(%rsp), %rax
    movq  %rax, WK_REQ+REQ_PROTO(%rsp)
    movq  $0, WK_REQ+REQ_STREAM_ID(%rsp)

    movq  %r14, %rdi
    movq  %r13, %rsi
    leaq  WK_REQ(%rsp), %rdx
    movq  WK_KEEPALIVE(%rsp), %rcx
    call  httpd_dispatch_req

    leaq  WK_READ_BUF(%rsp), %rdi
    leaq  WK_BUF_LEN(%rsp), %rsi
    movq  %r15, %rdx
    call  httpd_conn_consume

    cmpq  $0, WK_KEEPALIVE(%rsp)
    je    .Lhcw_done
    cmpq  $0, SRV_RUNNING(%r14)
    je    .Lhcw_done
    jmp   .Lhcw_h1_loop

    # ==================== HTTP/2 (h2c) Frame Loop ====================
.Lhcw_h2_loop:
    cmpq  $0, SRV_RUNNING(%r14)
    je    .Lhcw_h2_goaway

    # Read 9-byte HTTP/2 frame header
    movq  %r13, %rdi
    leaq  WK_READ_BUF(%rsp), %rsi
    leaq  WK_BUF_LEN(%rsp), %rdx
    movq  $WK_READ_CAP, %rcx
    movq  $9, %r8
    call  httpd_conn_read_exact
    testq %rax, %rax
    js    .Lhcw_done

    # Decode 24-bit frame_len -> %r15
    leaq  WK_READ_BUF(%rsp), %rbx
    movzbl 0(%rbx), %r15d
    shlq  $8, %r15
    movzbl 1(%rbx), %eax
    orq   %rax, %r15
    shlq  $8, %r15
    movzbl 2(%rbx), %eax
    orq   %rax, %r15

    cmpq  $H2_MAX_FRAME_SIZE, %r15
    ja    .Lhcw_h2_goaway

    # Read 9 + frame_len bytes total
    leaq  9(%r15), %r8
    movq  %r13, %rdi
    leaq  WK_READ_BUF(%rsp), %rsi
    leaq  WK_BUF_LEN(%rsp), %rdx
    movq  $WK_READ_CAP, %rcx
    call  httpd_conn_read_exact
    testq %rax, %rax
    js    .Lhcw_done

    # Extract type(al), flags(ah), stream_id(%rdx)
    leaq  WK_READ_BUF(%rsp), %rbx
    movzbl 5(%rbx), %edx
    shlq  $8, %rdx
    movzbl 6(%rbx), %eax
    orq   %rax, %rdx
    shlq  $8, %rdx
    movzbl 7(%rbx), %eax
    orq   %rax, %rdx
    shlq  $8, %rdx
    movzbl 8(%rbx), %eax
    orq   %rax, %rdx
    andq  $0x7fffffff, %rdx     # stream_id

    movzbl 3(%rbx), %eax        # frame_type
    movzbl 4(%rbx), %ecx        # frame_flags

    cmpq  $H2_FRAME_SETTINGS, %rax
    je    .Lh2_on_settings
    cmpq  $H2_FRAME_PING, %rax
    je    .Lh2_on_ping
    cmpq  $H2_FRAME_GOAWAY, %rax
    je    .Lhcw_done
    cmpq  $H2_FRAME_HEADERS, %rax
    je    .Lh2_on_headers
    cmpq  $H2_FRAME_DATA, %rax
    je    .Lh2_on_data
    jmp   .Lh2_consume

.Lh2_on_settings:
    testb $H2_FLAG_ACK, %cl
    jnz   .Lh2_consume
    movq  %r13, %rdi
    leaq  hd_h2_settings_ack(%rip), %rsi
    movq  $hd_h2_settings_ack_len, %rdx
    call  httpd_write_all
    jmp   .Lh2_consume

.Lh2_on_ping:
    testb $H2_FLAG_ACK, %cl
    jnz   .Lh2_consume
    cmpq  $8, %r15
    jne   .Lh2_consume
    movq  %r13, %rdi
    movq  $(H2_FRAME_PING | (H2_FLAG_ACK << 8)), %rsi
    xorq  %rdx, %rdx
    leaq  9(%rbx), %rcx
    movq  $8, %r8
    call  httpd_h2_send_frame
    jmp   .Lh2_consume

.Lh2_on_headers:
    # rbx = frame_hdr, r15 = payload_len, cl = flags, rdx = stream_id
    leaq  9(%rbx), %rdi         # hpack_ptr
    movq  %r15, %rsi            # hpack_len

    testb $H2_FLAG_PADDED, %cl
    jz    .Lh2_hdr_nopad
    testq %rsi, %rsi
    jz    .Lh2_consume
    movzbl (%rdi), %eax         # pad_len
    incq  %rdi
    decq  %rsi
    cmpq  %rsi, %rax
    ja    .Lh2_consume
    subq  %rax, %rsi
.Lh2_hdr_nopad:
    testb $H2_FLAG_PRIORITY, %cl
    jz    .Lh2_hdr_noprio
    cmpq  $5, %rsi
    jb    .Lh2_consume
    addq  $5, %rdi
    subq  $5, %rsi
.Lh2_hdr_noprio:
    gas_push rdx  # save stream_id
    gas_push rcx  # save flags
    gas_push rdi  # save hpack_ptr
    gas_push rsi  # save hpack_len

    leaq  WK_METHOD_BUF+32(%rsp), %rdx
    leaq  WK_PATH_BUF+32(%rsp), %rcx
    call  httpd_hpack_parse_headers

    gas_pop rsi  # hpack_len
    gas_pop rdi  # hpack_ptr
    gas_pop rcx  # flags
    gas_pop rdx  # stream_id

    testb $H2_FLAG_END_STREAM, %cl
    jz    .Lh2_hdr_pending

    # Complete request (no body) -> dispatch immediately
    leaq  WK_METHOD_BUF(%rsp), %rax
    movq  %rax, WK_REQ+REQ_METHOD(%rsp)
    leaq  WK_PATH_BUF(%rsp), %rax
    movq  %rax, WK_REQ+REQ_PATH(%rsp)
    movq  %rdi, WK_REQ+REQ_RAW(%rsp)
    movq  %rsi, WK_REQ+REQ_RAW_LEN(%rsp)
    movq  $PROTO_HTTP2, WK_REQ+REQ_PROTO(%rsp)
    movq  %rdx, WK_REQ+REQ_STREAM_ID(%rsp)

    movq  %r14, %rdi
    movq  %r13, %rsi
    leaq  WK_REQ(%rsp), %rdx
    xorq  %rcx, %rcx
    call  httpd_dispatch_req
    jmp   .Lh2_consume

.Lh2_hdr_pending:
    # Save pending stream for subsequent DATA frame(s)
    movq  %rdx, WK_PEND_SID(%rsp)
    movq  $0, WK_PEND_BLEN(%rsp)
    leaq  WK_PEND_METHOD(%rsp), %rdi
    leaq  WK_METHOD_BUF(%rsp), %rsi
    movq  $32, %rdx
    call  httpd_copy_cstr
    leaq  WK_PEND_PATH(%rsp), %rdi
    leaq  WK_PATH_BUF(%rsp), %rsi
    movq  $1024, %rdx
    call  httpd_copy_cstr
    jmp   .Lh2_consume

.Lh2_on_data:
    # rbx = frame_hdr, r15 = payload_len, cl = flags, rdx = stream_id
    leaq  9(%rbx), %rdi         # data_ptr
    movq  %r15, %rsi            # data_len

    testb $H2_FLAG_PADDED, %cl
    jz    .Lh2_data_nopad
    testq %rsi, %rsi
    jz    .Lh2_consume
    movzbl (%rdi), %eax
    incq  %rdi
    decq  %rsi
    cmpq  %rsi, %rax
    ja    .Lh2_consume
    subq  %rax, %rsi
.Lh2_data_nopad:
    # Send WINDOW_UPDATE for connection (stream 0) if payload_len > 0
    testq %r15, %r15
    jz    .Lh2_data_buf
    gas_push rdx, rcx, rdi, rsi
    subq  $16, %rsp
    movl  %r15d, %eax
    bswapl %eax
    movl  %eax, 0(%rsp)
    movq  %r13, %rdi
    movq  $H2_FRAME_WINUPD, %rsi
    xorq  %rdx, %rdx
    movq  %rsp, %rcx
    movq  $4, %r8
    call  httpd_h2_send_frame
    addq  $16, %rsp
    gas_pop rsi, rdi, rcx, rdx

.Lh2_data_buf:
    cmpq  WK_PEND_SID(%rsp), %rdx
    jne   .Lh2_consume

    # Append data_ptr[0..data_len) into WK_PEND_BODY
    movq  WK_PEND_BLEN(%rsp), %r8
    xorq  %r9, %r9
.Lh2_data_cp:
    cmpq  %rsi, %r9
    jae   .Lh2_data_cp_done
    cmpq  $WK_PEND_BCAP, %r8
    jae   .Lh2_data_cp_done
    movb  (%rdi,%r9,1), %al
    movb  %al, WK_PEND_BODY(%rsp,%r8,1)
    incq  %r8
    incq  %r9
    jmp   .Lh2_data_cp
.Lh2_data_cp_done:
    movq  %r8, WK_PEND_BLEN(%rsp)

    testb $H2_FLAG_END_STREAM, %cl
    jz    .Lh2_consume

    # Dispatch completed pending stream
    leaq  WK_PEND_METHOD(%rsp), %rax
    movq  %rax, WK_REQ+REQ_METHOD(%rsp)
    leaq  WK_PEND_PATH(%rsp), %rax
    movq  %rax, WK_REQ+REQ_PATH(%rsp)
    leaq  WK_PEND_BODY(%rsp), %rax
    movq  %rax, WK_REQ+REQ_RAW(%rsp)
    movq  %r8, WK_REQ+REQ_RAW_LEN(%rsp)
    movq  $PROTO_HTTP2, WK_REQ+REQ_PROTO(%rsp)
    movq  %rdx, WK_REQ+REQ_STREAM_ID(%rsp)
    movq  $0, WK_PEND_SID(%rsp)

    movq  %r14, %rdi
    movq  %r13, %rsi
    leaq  WK_REQ(%rsp), %rdx
    xorq  %rcx, %rcx
    call  httpd_dispatch_req

.Lh2_consume:
    leaq  WK_READ_BUF(%rsp), %rdi
    leaq  WK_BUF_LEN(%rsp), %rsi
    leaq  9(%r15), %rdx
    call  httpd_conn_consume
    jmp   .Lhcw_h2_loop

.Lhcw_h2_goaway:
    movq  %r13, %rdi
    leaq  hd_h2_goaway_ok(%rip), %rsi
    movq  $hd_h2_goaway_ok_len, %rdx
    call  httpd_write_all

    # Graceful half-close: send FIN and drain client's unread frames (e.g. SETTINGS ACK) to avoid TCP RST
    movq  $SYS_SHUTDOWN, %rax
    movq  %r13, %rdi
    movq  $SHUT_WR, %rsi
    syscall
.Lhcw_h2_drain:
    movq  $0, WK_BUF_LEN(%rsp)
    movq  %r13, %rdi
    leaq  WK_READ_BUF(%rsp), %rsi
    leaq  WK_BUF_LEN(%rsp), %rdx
    movq  $WK_READ_CAP, %rcx
    call  httpd_conn_read_more
    testq %rax, %rax
    jg    .Lhcw_h2_drain

.Lhcw_done:
    xorq  %rax, %rax
    addq  $WK_FRAME_SIZE, %rsp
    gas_pop r15, r14, r13, r12, rbx, rbp
    ret

# Internal: httpd_close_conn(rdi=srv, rsi=slot)
.section .text.httpd_close_conn,"ax",@progbits
httpd_close_conn:
    gas_push r12, r13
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
    close_fd CONN_FD(%r13)

    # Destroy coroutine
    movq  CONN_CORO(%r13), %rdi
    testq %rdi, %rdi
    jz    .Lhcc_clr
    call  coro_destroy
.Lhcc_clr:
    movq  $0, CONN_CORO(%r13)
    movq  $0, CONN_ACTIVE(%r13)
    gas_pop r13, r12
    ret

# httpd_create(rdi=port) -> rax = server_ptr (or 0 on failure)
.gas_comdat httpd_create
httpd_create:
    gas_push rbp
    movq  %rsp, %rbp
    gas_push r12, r13, r14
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
    close_fd %r14
.Lhc_close_lfd:
    close_fd %r13
.Lhc_fail:
    xorq  %rax, %rax
.Lhc_done:
    addq  $32, %rsp
    gas_pop r14, r13, r12, rbp
    ret

# httpd_set_handler(rdi=srv, rsi=handler_fn, rdx=ctx) -> rax (0 ok, <0 err)
.gas_comdat httpd_set_handler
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
httpd_stop:
    testq %rdi, %rdi
    jz    .Lhst_ret
    movq  $0, SRV_RUNNING(%rdi)
.Lhst_ret:
    ret

# httpd_step(rdi=srv, rsi=timeout_ms) -> rax = completed connections in this tick (or <0)
.gas_comdat httpd_step
httpd_step:
    gas_push rbp
    movq  %rsp, %rbp
    gas_push rbx, r12, r13, r14, r15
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
    testq %rax, %rax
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
    close_fd %rbx
    jmp   .Lhs_accept_loop

.Lhs_got_slot:
    # rsi = conn_slot, rbx = client_fd
    movq  %rbx, CONN_FD(%rsi)
    movq  %r12, CONN_SRV(%rsi)
    movq  $1, CONN_ACTIVE(%rsi)
    gas_push rsi

    # Create stackful coroutine for this connection: coro_create(worker, slot, 0)
    leaq  httpd_conn_worker(%rip), %rdi
    # rsi already holds conn_slot
    xorq  %rdx, %rdx
    call  coro_create
    gas_pop rsi
    testq %rax, %rax
    jz    .Lhs_coro_fail
    movq  %rax, CONN_CORO(%rsi)

    # Register client_fd in epoll with data.u64 = conn_slot
    movl  $EPOLLIN, 0(%rsp)
    movq  %rsi, 4(%rsp)
    gas_push rsi
    movq  $SYS_EPOLL_CTL, %rax
    movq  SRV_EPOLL_FD(%r12), %rdi
    movq  $EPOLL_CTL_ADD, %rsi
    movq  (%rsp), %rcx
    movq  CONN_FD(%rcx), %rdx
    leaq  8(%rsp), %r10         # rsp+8 because we pushed rsi
    syscall
    gas_pop rsi

    # Immediately resume coroutine once (handles fast requests in 1 shot!)
    gas_push rsi
    movq  CONN_CORO(%rsi), %rdi
    xorq  %rsi, %rsi
    call  coro_resume
    gas_pop rsi

    gas_push rsi
    movq  CONN_CORO(%rsi), %rdi
    call  coro_status
    gas_pop rsi
    cmpq  $CORO_DEAD, %rax
    jne   .Lhs_accept_loop

    movq  %r12, %rdi
    call  httpd_close_conn
    incq  %r15
    incq  SRV_HANDLED(%r12)
    jmp   .Lhs_accept_loop

.Lhs_coro_fail:
    movq  $0, CONN_ACTIVE(%rsi)
    close_fd %rbx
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
    gas_pop r15, r14, r13, r12, rbx, rbp
    ret

# httpd_serve(rdi=srv) -> rax (0 ok, <0 err)
.gas_comdat httpd_serve
httpd_serve:
    gas_push r12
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
    gas_pop r12
    ret

# httpd_destroy(rdi=srv) -> rax (0 ok, <0 err)
.gas_comdat httpd_destroy
httpd_destroy:
    gas_push r12, r13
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
    close_fd SRV_EPOLL_FD(%r12)

    close_fd SRV_LISTEN_FD(%r12)

    movq  $SYS_MUNMAP, %rax
    movq  %r12, %rdi
    movq  $SRV_PAGE_SIZE, %rsi
    syscall

    xorq  %rax, %rax
    jmp   .Lhd_ret
.Lhd_err:
    movq  $EINVAL_NEG, %rax
.Lhd_ret:
    gas_pop r13, r12
    ret
