# tests/test_httpd.s — Live HTTP/1.0, HTTP/1.1 Keep-Alive, & HTTP/2 (h2c) test server for `httpd`
.include "httpd/httpd.inc"

.section .rodata
p_hello:     .asciz "/hello"
p_ping:      .asciz "/ping"
p_proto:     .asciz "/proto"
p_echo:      .asciz "/echo"
p_stop:      .asciz "/stop"
ct_text:     .asciz "text/plain"
ct_json:     .asciz "application/json"
body_hello:  .ascii "hello from asmr httpd!\n"
.equ body_hello_len, . - body_hello
body_ping:   .ascii "{\"ok\":true}\n"
.equ body_ping_len, . - body_ping
body_stop:   .ascii "bye\n"
.equ body_stop_len, . - body_stop
body_404:    .ascii "not found\n"
.equ body_404_len, . - body_404
body_p10:    .ascii "http/1.0\n"
.equ body_p10_len, . - body_p10
body_p11:    .ascii "http/1.1\n"
.equ body_p11_len, . - body_p11
body_p2:     .ascii "http/2\n"
.equ body_p2_len, . - body_p2

.section .text

streq:
    xorq  %rcx, %rcx
.Lse_l:
    movzbl (%rdi,%rcx,1), %eax
    movzbl (%rsi,%rcx,1), %edx
    cmpb  %dl, %al
    jne   .Lse_no
    testb %al, %al
    jz    .Lse_yes
    incq  %rcx
    jmp   .Lse_l
.Lse_yes:
    movq  $1, %rax
    ret
.Lse_no:
    xorq  %rax, %rax
    ret

# my_handler(rdi=req, rsi=fd, rdx=srv)
my_handler:
    pushq %r12
    pushq %r13
    pushq %r14
    pushq %r15
    movq  %rdi, %r15
    movq  HTTPD_REQ_PATH(%rdi), %r12
    movq  %rsi, %r13
    movq  %rdx, %r14

    movq  %r12, %rdi
    leaq  p_hello(%rip), %rsi
    call  streq
    testq %rax, %rax
    jnz   .Lmh_hello

    movq  %r12, %rdi
    leaq  p_ping(%rip), %rsi
    call  streq
    testq %rax, %rax
    jnz   .Lmh_ping

    movq  %r12, %rdi
    leaq  p_proto(%rip), %rsi
    call  streq
    testq %rax, %rax
    jnz   .Lmh_proto

    movq  %r12, %rdi
    leaq  p_echo(%rip), %rsi
    call  streq
    testq %rax, %rax
    jnz   .Lmh_echo

    movq  %r12, %rdi
    leaq  p_stop(%rip), %rsi
    call  streq
    testq %rax, %rax
    jnz   .Lmh_stop

    movq  %r13, %rdi
    movq  $404, %rsi
    leaq  ct_text(%rip), %rdx
    leaq  body_404(%rip), %rcx
    movq  $body_404_len, %r8
    call  httpd_send_response
    jmp   .Lmh_ret

.Lmh_hello:
    movq  %r13, %rdi
    movq  $200, %rsi
    leaq  ct_text(%rip), %rdx
    leaq  body_hello(%rip), %rcx
    movq  $body_hello_len, %r8
    call  httpd_send_response
    jmp   .Lmh_ret

.Lmh_ping:
    movq  %r13, %rdi
    movq  $200, %rsi
    leaq  ct_json(%rip), %rdx
    leaq  body_ping(%rip), %rcx
    movq  $body_ping_len, %r8
    call  httpd_send_response
    jmp   .Lmh_ret

.Lmh_proto:
    movq  HTTPD_REQ_PROTO(%r15), %rax
    cmpq  $HTTPD_PROTO_HTTP2, %rax
    je    .Lmh_p2
    cmpq  $HTTPD_PROTO_HTTP10, %rax
    je    .Lmh_p10
    leaq  body_p11(%rip), %rcx
    movq  $body_p11_len, %r8
    jmp   .Lmh_p_send
.Lmh_p10:
    leaq  body_p10(%rip), %rcx
    movq  $body_p10_len, %r8
    jmp   .Lmh_p_send
.Lmh_p2:
    leaq  body_p2(%rip), %rcx
    movq  $body_p2_len, %r8
.Lmh_p_send:
    movq  %r13, %rdi
    movq  $200, %rsi
    leaq  ct_text(%rip), %rdx
    call  httpd_send_response
    jmp   .Lmh_ret

.Lmh_echo:
    movq  %r13, %rdi
    movq  $200, %rsi
    leaq  ct_text(%rip), %rdx
    movq  HTTPD_REQ_RAW(%r15), %rcx
    movq  HTTPD_REQ_RAW_LEN(%r15), %r8
    call  httpd_send_response
    jmp   .Lmh_ret

.Lmh_stop:
    movq  %r13, %rdi
    movq  $200, %rsi
    leaq  ct_text(%rip), %rdx
    leaq  body_stop(%rip), %rcx
    movq  $body_stop_len, %r8
    call  httpd_send_response
    movq  %r14, %rdi
    call  httpd_stop

.Lmh_ret:
    popq  %r15
    popq  %r14
    popq  %r13
    popq  %r12
    ret

.globl _start # asff: allow - standalone test executable
_start:
    # Create server on port 18942
    movq  $18942, %rdi
    call  httpd_create
    testq %rax, %rax
    jz    .Lfail
    movq  %rax, %r12

    movq  %r12, %rdi
    leaq  my_handler(%rip), %rsi
    movq  %r12, %rdx
    call  httpd_set_handler

    movq  %r12, %rdi
    call  httpd_serve

    movq  %r12, %rdi
    call  httpd_destroy

    movq  $60, %rax
    xorq  %rdi, %rdi
    syscall

.Lfail:
    movq  $60, %rax
    movq  $1, %rdi
    syscall
