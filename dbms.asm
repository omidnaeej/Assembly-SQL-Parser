; Simple SQL-like DBMS REPL in NASM
; Supports CREATE TABLE, INSERT INTO, DESCRIBE, DROP TABLE, SHOW TABLES, and SELECT.
; SELECT supports *, specific columns, and a WHERE clause with =, !=, <, >, <=, >=.

    sys_read         equ     0
    sys_write        equ     1
    sys_open         equ     2
    sys_close        equ     3
    sys_unlink       equ     87
    sys_exit         equ     60
    sys_getdents64   equ     217
    sys_rename       equ     82

    stdin            equ     0
    stdout           equ     1

    O_RDONLY         equ     0q000000
    O_WRONLY         equ     0q000001
    O_CREAT          equ     0q000100
    O_EXCL           equ     0q000200
    O_APPEND         equ     0q002000

    sys_IRUSR        equ     0q400
    sys_IWUSR        equ     0q200

    NL               equ     0xA
    Space            equ     0x20

section .data
    err_tbl_exists       db 'Error: Table already exists', NL, 0
    err_tbl_not_found    db 'Error: Table not found',      NL, 0
    err_drop_not_found   db 'Error: Table does not exist',      NL, 0
    err_invalid          db 'Error: Invalid syntax',       NL, 0
    err_val_count        db 'Error: Invalid number of values', NL, 0
    err_type_mismatch    db 'Error: Type mismatch',        NL, 0
    err_col_not_found    db 'Error: Column not found',      NL, 0
    err_unsupported_op   db 'Error: Unsupported operator in WHERE clause', NL, 0
    err_where_missing    db 'Error: DELETE statement must have a WHERE clause', NL, 0
    err_tbl_corrupted   db 'Error:Invalid or corrupted table file', NL, 0

    str_CREATE           db 'CREATE',0
    str_TABLE            db 'TABLE',0
    str_INSERT           db 'INSERT',0
    str_INTO             db 'INTO',0
    str_DELETE           db 'DELETE',0
    str_DESCRIBE         db 'DESCRIBE',0
    str_DROP             db 'DROP',0
    str_SHOW             db 'SHOW',0
    str_TABLES           db 'TABLES',0
    str_SELECT           db 'SELECT',0
    str_FROM             db 'FROM',0
    str_FROM_padded      db ' FROM ',0
    str_WHERE            db 'WHERE',0
    exit_str             db '1',0

    all_cols             db '*',0
    comma_str            db ',',0

    type_int             db 'int',0
    type_string          db 'str',0

    newline              db NL, 0
    dot                  db '.',0
    dotdot               db '..',0

section .bss
    fname_buf            resb 128
    line_buf             resb 512
    header_buf           resb 512
    record_buf           resb 512
    token_buf            resb 64
    dir_buf              resb 1024
    input_buf            resb 1024
    input_buf_ptr        resq 1
    input_buf_len        resq 1
    where_clause_buf     resb 512
    file_read_buf        resb 1024
    file_read_ptr        resq 1
    file_read_len        resq 1
    op_buf               resb 2

    select_cols_buf      resb 512
    select_indices       resb 64
    select_indices_count resq 1

    tmp_fname_buf        resb 128

section .text
    global _start

%include "template_io.inc"

; struct linux_dirent64
%define d_reclen_off 16
%define d_name_off 19

%macro clear_buffer 2
    push rdi
    push rcx
    push rax
    mov rdi, %1
    mov rcx, %2
    xor al, al
    rep stosb
    pop rax
    pop rcx
    pop rdi
%endmacro

;----------------------------------------
; strlen: returns length of string in RDI
strlen:
    xor rax, rax
.loop:
    cmp byte [rdi + rax], 0
    je .done
    inc rax
    jmp .loop
.done:
    ret

;----------------------------------------
; strcpy: copies string from RSI to RDI
strcpy:
.loop:
    mov al, [rsi]
    mov [rdi], al
    cmp al, 0
    je .done
    inc rsi
    inc rdi
    jmp .loop
.done:
    ret

;----------------------------------------
; strcmp: Returns <0, 0, >0 like standard C strcmp
strcmp:
    push rbx
.loop:
    mov al, [rdi]
    mov bl, [rsi]
    cmp al, bl
    jne .ne
    test al, al
    je .eq
    inc rdi
    inc rsi
    jmp .loop
.ne:
    sub al, bl
    movsx rax, al
    jmp .done
.eq:
    xor rax, rax
.done:
    pop rbx
    ret

;----------------------------------------
; parse_token_from: treats space and operators as delimiters
parse_token_from:
    mov rbx, rsi
.skip_ws:
    mov al, [rbx]
    cmp al, Space
    je .inc_and_skip
    cmp al, 0
    je .done
    jmp .copy
.inc_and_skip:
    inc rbx
    jmp .skip_ws
.copy:
    mov al, [rbx]
    cmp al, Space
    je .done
    cmp al, 0
    je .done
    cmp al, '('
    je .done
    cmp al, ')'
    je .done
    cmp al, '='
    je .done
    cmp al, '<'
    je .done
    cmp al, '>'
    je .done
    cmp al, '!'
    je .done
    mov [rdi], al
    inc rdi
    inc rbx
    jmp .copy
.done:
    mov byte [rdi], 0
    ret

;----------------------------------------
; parse_select_token
; RSI -> current position in select_cols_buf
; RDI -> destination buffer (token_buf)
; Copies one token (letters/digits/underscores) until comma, space, or 0.
; - Skips leading spaces.
; - Leaves RBX at the first delimiter after the token (space/comma/0).
; - Null-terminates the copied token in RDI.
parse_select_token:
    mov rbx, rsi
.skip_ws:
    mov al, [rbx]
    cmp al, ' '
    je .inc_ws
    jmp .copy
.inc_ws:
    inc rbx
    jmp .skip_ws
.copy:
    mov al, [rbx]
    cmp al, 0
    je .done
    cmp al, ' '
    je .done
    cmp al, ','
    je .done
    mov [rdi], al
    inc rdi
    inc rbx
    jmp .copy
.done:
    mov byte [rdi], 0
    ret

;----------------------------------------
parse_parenthesized_list:
    push rbx
    xor rcx, rcx
    mov rbx, rsi
.find_lp:
    mov al, [rbx]
    cmp al, '('
    jne .inc_rb
    inc rbx
    jmp .copy_lp
.inc_rb:
    inc rbx
    jmp .find_lp
.copy_lp:
    mov al, [rbx]
    cmp al, ')'
    je .done_list
    mov [rdi], al
    inc rdi
    inc rbx
    inc rcx
    jmp .copy_lp
.done_list:
    mov byte [rdi], 0
    mov rax, rcx
    pop rbx
    ret

;----------------------------------------
; validate_header_format
; Validates header in RSI (null-terminated) has one or more fields:
;   name:type[,name:type...]
; where type ∈ {int,str}, name non-empty, commas separate fields.
; Returns: RAX=0 ok, RAX=1 invalid
validate_header_format:
    push rsi
    push rdi
    push rbx
    push r12

    ; Empty?
    mov al, [rsi]
    cmp al, 0
    je .bad

    xor r12, r12                ; field_count = 0

.field_start:
    ; find ':' and ensure name_len>0 and no ',' before ':'
    mov rbx, rsi                ; name_start
    xor rcx, rcx                ; name_len = 0
.find_colon:
    mov al, [rsi]
    cmp al, 0
    je .bad                     ; no ':' in this field
    cmp al, ':'
    je .have_colon
    cmp al, ','
    je .bad                     ; comma before ':' -> invalid
    inc rsi
    inc rcx
    jmp .find_colon

.have_colon:
    cmp rcx, 0
    je .bad                     ; empty name
    inc rsi                     ; move past ':'

    ; type must be "int" or "str" and end at ',' or '\0'
    mov rdx, rsi                ; type_start
    lea rdi, [type_int]
    mov rsi, rdx
    call strcmp_field           ; strict, stops at ',' or 0
    test rax, rax
    je .type_ok
    lea rdi, [type_string]
    mov rsi, rdx
    call strcmp_field
    test rax, rax
    jne .bad

.type_ok:
    ; advance to next delimiter (',' or '\0')
    mov rsi, rdx
.advance_to_delim:
    mov al, [rsi]
    cmp al, 0
    je .end_field
    cmp al, ','
    je .comma_found
    inc rsi
    jmp .advance_to_delim

.comma_found:
    inc rsi
    inc r12                     ; field_count++
    jmp .field_start

.end_field:
    inc r12                     ; count last field
    cmp r12, 0
    je .bad
    xor rax, rax                ; ok
    jmp .done

.bad:
    mov rax, 1

.done:
    pop r12
    pop rbx
    pop rdi
    pop rsi
    ret

;----------------------------------------
validate_record:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    mov al, [r12]
    cmp al, 0
    je .h_is_empty
    mov r14, 1
.h_count_loop:
    mov al, [r12]
    cmp al, 0
    je .h_count_done
    cmp al, ','
    jne .h_count_next
    inc r14
.h_count_next:
    inc r12
    jmp .h_count_loop
.h_is_empty:
    mov r14, 0
.h_count_done:
    mov r13, rsi
    mov al, [r13]
    cmp al, 0
    je .r_is_empty
    mov r15, 1
.r_count_loop:
    mov al, [r13]
    cmp al, 0
    je .r_count_done
    cmp al, ','
    jne .r_count_next
    inc r15
.r_count_next:
    inc r13
    jmp .r_count_loop
.r_is_empty:
    mov r15, 0
.r_count_done:
    cmp r14, r15
    jne .err_count
    mov r12, rdi
    mov r13, rsi
.type_check_loop:
    mov al, [r12]
    cmp al, 0
    je .validation_ok
    mov r14, r12
.find_colon:
    mov al, [r14]
    cmp al, ':'
    je .found_colon
    cmp al, ','
    je .err_mismatch
    cmp al, 0
    je .err_mismatch
    inc r14
    jmp .find_colon
.found_colon:
    inc r14
    mov r15, r14
.find_type_end:
    mov al, [r15]
    cmp al, ','
    je .type_end_found
    cmp al, 0
    je .type_end_found
    inc r15
    jmp .find_type_end
.type_end_found:
    mov bl, [r15]
    mov byte [r15], 0
    mov rdi, r14
    push rsi
    lea rsi, [type_int]
    call strcmp
    pop rsi
    cmp rax, 0
    je .is_int_type
    mov rdi, r14
    push rsi
    lea rsi, [type_string]
    call strcmp
    pop rsi
    cmp rax, 0
    jne .type_check_failed
    jmp .is_string_type
.type_check_failed:
    mov byte [r15], bl
    jmp .err_mismatch
.is_int_type:
    mov byte [r15], bl
    mov r14, r13
.check_digit_loop:
    mov al, [r14]
    cmp al, ','
    je .field_validated
    cmp al, 0
    je .field_validated
    cmp al, '0'
    jl .err_mismatch
    cmp al, '9'
    jg .err_mismatch
    inc r14
    jmp .check_digit_loop
.is_string_type:
    mov byte [r15], bl
    cmp byte [r13], '"'
    jne .err_mismatch
    mov r14, r13
.find_closing_quote:
    inc r14
    mov al, [r14]
    cmp al, '"'
    je .found_closing_quote
    cmp al, 0
    je .err_mismatch
    jmp .find_closing_quote
.found_closing_quote:
    inc r14
    mov al, [r14]
    cmp al, ','
    je .field_validated
    cmp al, 0
    je .field_validated
    jmp .err_mismatch
.field_validated:
.next_header_field:
    mov al, [r12]
    cmp al, ','
    je .found_h_comma
    cmp al, 0
    je .type_check_loop
    inc r12
    jmp .next_header_field
.found_h_comma:
    inc r12
.next_record_field:
    mov al, [r13]
    cmp al, ','
    je .found_r_comma
    cmp al, 0
    je .type_check_loop
    inc r13
    jmp .next_record_field
.found_r_comma:
    inc r13
    jmp .type_check_loop
.validation_ok:
    xor rax, rax
    jmp .done
.err_count:
    lea rax, [err_val_count]
    jmp .done
.err_mismatch:
    lea rax, [err_type_mismatch]
.done:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

;----------------------------------------
read_record:
    clear_buffer record_buf, 512
    mov     r12, [file_read_ptr]
    mov     r13, [file_read_len]
    lea     r14, [file_read_buf]
    add     r14, r13
.check_if_more_data_needed:
    cmp     r12, r14
    jge     .read_more_data
.find_nl_loop:
    cmp     r12, r14
    jge     .end_of_buffer_found
    cmp     byte [r12], NL
    je      .nl_found
    inc     r12
    jmp     .find_nl_loop
.end_of_buffer_found:
    lea     rdi, [record_buf]
    mov     rsi, [file_read_ptr]
    mov     rcx, r12
    sub     rcx, [file_read_ptr]
    rep     movsb
    mov     byte [rdi], 0
    mov     qword [file_read_ptr], r12
    jmp     .read_more_data
.nl_found:
    mov     rcx, r12
    sub     rcx, [file_read_ptr]
    cmp     rcx, 0
    je      .empty_record
    
    ; NEW: Check for a preceding carriage return (\r) and adjust length
    mov     rdx, r12
    dec     rdx
    cmp     byte [rdx], 0xD
    jne     .no_cr_record
    dec     rcx
.no_cr_record:
    lea     rdi, [record_buf]
    mov     rsi, [file_read_ptr]
    rep     movsb
    mov     byte [rdi], 0
    
    inc     r12
    mov     qword [file_read_ptr], r12
    mov     rax, 1
    ret
.empty_record:
    mov     byte [record_buf], 0
    inc     r12
    mov     qword [file_read_ptr], r12
    mov     rax, 1
    ret
.read_more_data:
    mov     rax, sys_read
    mov     rdi, r9
    lea     rsi, [file_read_buf]
    mov     rdx, 1024
    syscall
    cmp     rax, 0
    jle     .eof
    mov     qword [file_read_len], rax
    lea     r12, [file_read_buf]
    mov     qword [file_read_ptr], r12
    jmp     .check_if_more_data_needed
.eof:
    mov     rax, 0
    ret

;----------------------------------------
; s_to_i: converts null-terminated string in RSI to integer in RAX
s_to_i:
    xor  rax, rax
.loop:
    movzx rcx, byte [rsi]
    cmp  rcx, '0'
    jl   .done
    cmp  rcx, '9'
    jg   .done
    sub  rcx, '0'
    imul rax, 10
    add  rax, rcx
    inc  rsi
    jmp  .loop
.done:
    ret

;----------------------------------------
; find_substring: Finds needle (RSI) in haystack (RDI)
find_substring:
    push rdi
    push rsi
    push rcx
    push r8
    push r9
.haystack_loop:
    cmp byte [rdi], 0
    je .not_found
    mov r8, rdi
    mov r9, rsi
.compare_loop:
    mov al, [r9]
    test al, al
    je .found_match
    mov cl, [r8]
    cmp al, cl
    jne .no_match_here
    inc r8
    inc r9
    jmp .compare_loop
.no_match_here:
    inc rdi
    jmp .haystack_loop
.found_match:
    mov rax, rdi
    jmp .done
.not_found:
    xor rax, rax
.done:
    pop r9
    pop r8
    pop rcx
    pop rsi
    pop rdi
    ret

;----------------------------------------
evaluate_where:
    push    r8
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    mov     r8, rsi
    clear_buffer token_buf, 64
    lea     rdi, [token_buf]
    mov     rsi, rdx
    call    parse_token_from
    mov     r12, rbx
    mov     r13, r12
    mov     byte [op_buf], 0
    mov     byte [op_buf+1], 0
    mov     al, [r13]
    mov     byte [op_buf], al
    cmp     al, '<'
    jne     .check_gt
    cmp     byte [r13+1], '='
    jne     .is_lt
    mov     byte [op_buf+1], '='
    add     r13, 2
    jmp     .got_op
.is_lt:
    add     r13, 1
    jmp     .got_op
.check_gt:
    cmp     al, '>'
    jne     .check_bang
    cmp     byte [r13+1], '='
    jne     .is_gt
    mov     byte [op_buf+1], '='
    add     r13, 2
    jmp     .got_op
.is_gt:
    add     r13, 1
    jmp     .got_op
.check_bang:
    cmp     al, '!'
    jne     .check_eq
    cmp     byte [r13+1], '='
    jne     .no_match
    mov     byte [op_buf+1], '='
    add     r13, 2
    jmp     .got_op
.check_eq:
    cmp     al, '='
    jne     .no_match
    add     r13, 1
.got_op:
    clear_buffer select_cols_buf, 512
    lea     rdi, [select_cols_buf]
    mov     rsi, r13
    call    parse_token_from
    lea     r12, [header_buf]
    xor     r14, r14
    mov     r15, 0
.find_col_loop:
    mov     al, [r12]
    cmp     al, 0
    je      .col_not_found
    lea     rdi, [token_buf]
    mov     rsi, r12
    call    strcmp_field
    cmp     rax, 0
    je      .col_found
.next_col:
    inc     r14
.find_comma:
    mov     al, [r12]
    cmp     al, 0
    je      .col_not_found
    cmp     al, ','
    je      .after_comma
    inc     r12
    jmp     .find_comma
.after_comma:
    inc     r12
    jmp     .find_col_loop
.col_found:
    mov     rbx, r12
.find_colon:
    mov     al, [rbx]
    cmp     al, 0
    je      .col_not_found
    cmp     al, ':'
    je      .colon_found
    inc     rbx
    jmp     .find_colon
.colon_found:
    inc     rbx
    lea     rdi, [type_int]
    mov     rsi, rbx
    call    strcmp_field
    test    rax, rax
    jne     .type_is_string
    mov     r15, 1
    jmp     .get_record_val
.type_is_string:
    mov     r15, 0
.get_record_val:
    mov     r12, r8
    xor     rbx, rbx
.field_loop:
    cmp     rbx, r14
    je      .value_found
.find_next_field:
    mov     al, [r12]
    cmp     al, 0
    je      .no_match
    cmp     al, ','
    je      .found_field_comma
    inc     r12
    jmp     .find_next_field
.found_field_comma:
    inc     rbx
    inc     r12
    jmp     .field_loop
.value_found:
    cmp     r15, 1
    je      .do_int_compare
.do_str_compare:
    lea     rdi, [select_cols_buf + 1]
    mov     rsi, r12
    inc     rsi
    call    strcmp_quoted
    cmp     byte [op_buf], '='
    je      .check_str_eq
    cmp     byte [op_buf], '!'
    je      .check_str_ne
    jmp     .no_match
.check_str_eq:
    test    rax, rax
    je      .match
    jmp     .no_match
.check_str_ne:
    test    rax, rax
    jne     .match
    jmp     .no_match
.do_int_compare:
    mov     rsi, r12
    call    s_to_i
    mov     rbx, rax
    lea     rsi, [select_cols_buf]
    call    s_to_i
    cmp     byte [op_buf+1], '='
    jne .no_two_char_int
    cmp     byte [op_buf], '<'
    je      .match_if_le_int
    cmp     byte [op_buf], '>'
    je      .match_if_ge_int
    cmp     byte [op_buf], '!'
    je      .match_if_ne_int
    jmp     .compare_eq_int
.no_two_char_int:
    cmp     byte [op_buf], '<'
    je      .match_if_lt_int
    cmp     byte [op_buf], '>'
    je      .match_if_gt_int
.compare_eq_int:
    cmp     rbx, rax
    je      .match
    jmp     .no_match
.match_if_lt_int:
    cmp     rbx, rax
    jl      .match
    jmp     .no_match
.match_if_le_int:
    cmp     rbx, rax
    jle     .match
    jmp     .no_match
.match_if_gt_int:
    cmp     rbx, rax
    jg      .match
    jmp     .no_match
.match_if_ge_int:
    cmp     rbx, rax
    jge     .match
    jmp     .no_match
.match_if_ne_int:
    cmp     rbx, rax
    jne     .match
    jmp     .no_match
.col_not_found:
    mov     rax, -1            ; signal "column not found"
    jmp     .pop_and_ret

.match:
    mov     rax, 1
    jmp     .pop_and_ret
.no_match:
    xor     rax, rax
.pop_and_ret:
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     r8
    ret

;----------------------------------------
validate_where_column:
    ; Parse first token (column) from where_clause_buf -> token_buf
    clear_buffer token_buf, 64
    lea     rdi, [token_buf]
    lea     rsi, [where_clause_buf]
    call    parse_token_from

    ; Scan header for an exact match
    lea     rsi, [header_buf]    ; header side
    lea     rdi, [token_buf]     ; token side
    xor     r14, r14             ; field index

.vhdr_scan:
    cmp     byte [rsi], 0
    je      .vhdr_not_found
    push    rsi
    push    rdi
    call    strcmp_field
    pop     rdi
    pop     rsi
    test    rax, rax
    je      .vhdr_ok
    ; advance to next field
.seek_comma:
    cmp     byte [rsi], 0
    je      .vhdr_not_found
    cmp     byte [rsi], ','
    je      .after_comma
    inc     rsi
    jmp     .seek_comma
.after_comma:
    inc     rsi
    inc     r14
    jmp     .vhdr_scan

.vhdr_not_found:
    lea     rsi, [err_col_not_found]
    call    printString
    mov     rax, 1               ; signal invalid
    ret

.vhdr_ok:
    xor     rax, rax              ; valid
    ret

;----------------------------------------
; strcmp_field (STRICT):
; Compare token (RDI, null-terminated) with a field name starting at RSI.
; Return 0 only if the token matches exactly and the header side is at a field
; boundary (: , or \0). Prevents prefix matches like "ag" == "age".
strcmp_field:
.loop:
    mov al, [rdi]          ; token char
    mov bl, [rsi]          ; header char

    cmp al, 0              ; token end?
    je  .end_token
    cmp bl, ':'            ; header field end?
    je  .end_header
    cmp bl, ','            ; header field end?
    je  .end_header
    cmp bl, 0              ; end of header string
    je  .end_header

    cmp al, bl
    jne .ne
    inc rdi
    inc rsi
    jmp .loop

.end_token:
    ; Match only if header is at a delimiter
    cmp bl, ':'
    je  .eq
    cmp bl, ','
    je  .eq
    cmp bl, 0
    je  .eq
    jmp .ne

.end_header:
    jmp .ne

.eq:
    xor rax, rax
    ret

.ne:
    sub al, bl
    movsx rax, al
    ret

;----------------------------------------
; strcmp_quoted: stops at closing quote
strcmp_quoted:
.loop:
    mov al, [rdi]
    mov bl, [rsi]
    cmp al, '"'
    je .done_eq
    cmp bl, '"'
    je .done_eq
    cmp al, bl
    jne .ne
    inc rdi
    inc rsi
    jmp .loop
.ne:
    sub al, bl
    movsx rax, al
    ret
.done_eq:
    xor rax, rax
    ret

;----------------------------------------
; create_table handler
create_table:
    lea rsi, [line_buf + 7]
    clear_buffer token_buf, 64
    lea rdi, [token_buf]
    call parse_token_from
    lea rsi, [token_buf]
    lea rdi, [str_TABLE]
    call strcmp
    jne .syntax_err_handler
    clear_buffer fname_buf, 128
    lea rdi, [fname_buf]
    mov rsi, rbx
    call parse_token_from
    clear_buffer header_buf, 512
    lea rsi, [line_buf]
    lea rdi, [header_buf]
    call parse_parenthesized_list
    mov r8, rax
    lea rdi, [fname_buf]
.find_null:
    cmp byte [rdi], 0
    je .append_tbl
    inc rdi
    jmp .find_null
.append_tbl:
    mov dword [rdi], '.tbl'
    mov rax, sys_open
    lea rdi, [fname_buf]
    mov rsi, O_RDONLY
    syscall
    cmp rax, 0
    jge .tbl_exists
    mov rax, sys_open
    lea rdi, [fname_buf]
    mov rsi, O_CREAT|O_WRONLY|O_EXCL
    mov rdx, sys_IRUSR|sys_IWUSR
    syscall
    cmp rax, 0
    jl .create_err
    mov r9, rax
    mov rax, sys_write
    mov rdi, r9
    lea rsi, [header_buf]
    mov rdx, r8
    syscall
    mov rax, sys_write
    mov rdi, r9
    lea rsi, [newline]
    mov rdx, 1
    syscall
    mov rax, sys_close
    mov rdi, r9
    syscall
    ret
.tbl_exists:
    lea rsi, [err_tbl_exists]
    jmp .handler_err
.create_err:
.syntax_err_handler:
    lea rsi, [err_invalid]
.handler_err:
    call printString
    ret

;----------------------------------------
; insert_into handler
insert_into:
    lea rsi, [line_buf + 7]
    clear_buffer token_buf, 64
    lea rdi, [token_buf]
    call parse_token_from
    lea rsi, [token_buf]
    lea rdi, [str_INTO]
    call strcmp
    jne .syntax_err_handler_ins
    clear_buffer fname_buf, 128
    lea rdi, [fname_buf]
    mov rsi, rbx
    call parse_token_from
    clear_buffer record_buf, 512
    lea rsi, [line_buf]
    lea rdi, [record_buf]
    call parse_parenthesized_list
    mov r8, rax
    lea rdi, [fname_buf]
.find_null_ins:
    cmp byte [rdi], 0
    je .append_tbl_ins
    inc rdi
    jmp .find_null_ins
.append_tbl_ins:
    mov dword [rdi], '.tbl'
    mov rax, sys_open
    lea rdi, [fname_buf]
    mov rsi, O_RDONLY
    syscall
    cmp rax, 0
    jl .ins_tbl_nf
    mov r9, rax
    clear_buffer header_buf, 512
    mov rax, sys_read
    mov rdi, r9
    lea rsi, [header_buf]
    mov rdx, 511
    syscall
    mov r10, rax
    mov rcx, 0
.clean_loop:
    cmp rcx, r10
    jge .clean_loop_done
    cmp byte [header_buf + rcx], NL
    jne .clean_loop_continue
    mov byte [header_buf + rcx], 0
    jmp .clean_loop_done
.clean_loop_continue:
    inc rcx
    jmp .clean_loop
.clean_loop_done:
    mov byte [header_buf + r10], 0

    lea rsi, [header_buf]
    call validate_header_format
    test rax, rax
    jne .ins_bad_header

    mov rax, sys_close
    mov rdi, r9
    syscall
    lea rdi, [header_buf]
    lea rsi, [record_buf]
    call validate_record
    cmp rax, 0
    jne .ins_validation_failed
    mov rax, sys_open
    lea rdi, [fname_buf]
    mov rsi, O_WRONLY|O_APPEND
    syscall
    cmp rax, 0
    jl .ins_err
    mov r9, rax
    mov rax, sys_write
    mov rdi, r9
    lea rsi, [record_buf]
    mov rdx, r8
    syscall
    mov rax, sys_write
    mov rdi, r9
    lea rsi, [newline]
    mov rdx, 1
    syscall
    mov rax, sys_close
    mov rdi, r9
    syscall
    ret
.ins_validation_failed:
    mov rsi, rax
    call printString
    ret
.ins_tbl_nf:
    lea rsi, [err_tbl_not_found]
    call printString
    ret
.syntax_err_handler_ins:
.ins_err:
    lea rsi, [err_invalid]
    call printString
    ret

.ins_bad_header:
    mov rax, sys_close
    mov rdi, r9
    syscall
    lea rsi, [err_tbl_corrupted]
    call printString
    ret


;----------------------------------------
; describe_table handler
describe_table:
    lea rsi, [line_buf + 9]
    clear_buffer fname_buf, 128
    lea rdi, [fname_buf]
    call parse_token_from
    lea rdi, [fname_buf]
.find_null:
    cmp byte [rdi], 0
    je .append_tbl
    inc rdi
    jmp .find_null
.append_tbl:
    mov dword [rdi], '.tbl'
    mov rax, sys_open
    lea rdi, [fname_buf]
    mov rsi, O_RDONLY
    syscall
    cmp rax, 0
    jl .tbl_not_found
    mov r9, rax
    clear_buffer header_buf, 512
    mov rax, sys_read
    mov rdi, r9
    lea rsi, [header_buf]
    mov rdx, 511
    syscall
    mov r10, rax
    mov rax, sys_close
    mov rdi, r9
    syscall
    mov rcx, 0
.find_nl_loop:
    cmp rcx, r10
    jge .process_header
    cmp byte [header_buf + rcx], NL
    je .nl_found
    inc rcx
    jmp .find_nl_loop
.nl_found:
    mov byte [header_buf + rcx], 0
.process_header:
    ; If no newline was found, rcx == r10  -> bad header
    cmp rcx, r10
    je  .bad_header_desc

    ; Validate header format
    lea rsi, [header_buf]
    call validate_header_format
    test rax, rax
    jne .bad_header_desc

    lea r12, [header_buf]
.field_loop:
    mov r13, r12
.find_comma_loop:
    mov al, [r13]
    cmp al, ','
    je .found_comma
    cmp al, 0
    je .found_null
    inc r13
    jmp .find_comma_loop
.found_comma:
    mov byte [r13], 0
    lea rsi, [r12]
    call printString
    lea rsi, [newline]
    call printString
    mov byte [r13], ','
    lea r12, [r13 + 1]
    jmp .field_loop
.found_null:
    lea rsi, [r12]
    call printString
    lea rsi, [newline]
    call printString
    ret
.tbl_not_found:
    lea rsi, [err_tbl_not_found]
    call printString
    ret

.bad_header_desc:
    lea rsi, [err_tbl_corrupted]
    call printString
    ret


;----------------------------------------
; drop_table handler
drop_table:
    lea rsi, [line_buf + 5]
    clear_buffer token_buf, 64
    lea rdi, [token_buf]
    call parse_token_from
    lea rsi, [token_buf]
    lea rdi, [str_TABLE]
    call strcmp
    jne .syntax_err_handler
    clear_buffer fname_buf, 128
    lea rdi, [fname_buf]
    mov rsi, rbx
    call parse_token_from
    lea rdi, [fname_buf]
.find_null:
    cmp byte [rdi], 0
    je .append_tbl
    inc rdi
    jmp .find_null
.append_tbl:
    mov dword [rdi], '.tbl'
    mov rax, sys_unlink
    lea rdi, [fname_buf]
    syscall
    test rax, rax
    jns .success
    lea rsi, [err_drop_not_found]
    call printString
.success:
    ret
.syntax_err_handler:
    lea rsi, [err_invalid]
    call printString
    ret

;----------------------------------------
; show_tables handler
show_tables:
    lea     rsi, [line_buf + 5]
    clear_buffer token_buf, 64
    lea     rdi, [token_buf]
    call    parse_token_from
    lea     rsi, [token_buf]
    lea     rdi, [str_TABLES]
    call    strcmp
    jne     .syntax_err_handler
    mov     rax, sys_open
    lea     rdi, [dot]
    mov     rsi, O_RDONLY
    syscall
    cmp     rax, 0
    jl      .open_dir_err
    mov     r9, rax
.read_dir_loop:
    clear_buffer dir_buf, 1024
    mov     rax, sys_getdents64
    mov     rdi, r9
    lea     rsi, [dir_buf]
    mov     rdx, 1024
    syscall
    cmp     rax, 0
    jle     .done_reading_dir
    mov     r10, rax
    mov     r11, 0
.process_entry_loop:
    cmp     r11, r10
    jge     .read_dir_loop
    lea     r12, [dir_buf + r11]
    movzx   r13, word [r12 + d_reclen_off]
    lea     r14, [r12 + d_name_off]
    lea     rdi, [r14]
    lea     rsi, [dot]
    call    strcmp
    je      .next_entry
    lea     rdi, [r14]
    lea     rsi, [dotdot]
    call    strcmp
    je      .next_entry
    mov     rdi, r14
    call    strlen
    cmp     rax, 4
    jl      .next_entry
    lea     r15, [r14 + rax - 4]
    cmp     dword [r15], '.tbl'
    jne     .next_entry
    mov     bl, [r15]
    mov     byte [r15], 0
    push    r11
    lea     rsi, [r14]
    call    printString
    lea     rsi, [newline]
    call    printString
    pop     r11
    mov     byte [r15], bl
.next_entry:
    add     r11, r13
    jmp     .process_entry_loop
.done_reading_dir:
    mov     rax, sys_close
    mov     rdi, r9
    syscall
    ret
.open_dir_err:
.syntax_err_handler:
    lea     rsi, [err_invalid]
    call    printString
    ret

;----------------------------------------
; print_field: prints a single field from a record buffer
print_field:
    push rsi
    push rcx
    push rdx
    push rax
    mov rsi, rdi
    xor rcx, rcx
.len_loop:
    mov al, [rsi + rcx]
    cmp al, ','
    je .len_done
    cmp al, 0
    je .len_done
    inc rcx
    jmp .len_loop
.len_done:
    mov rax, sys_write
    mov rdx, rcx
    mov rsi, rdi
    mov rdi, stdout
    syscall
    pop rax
    pop rdx
    pop rcx
    pop rsi
    ret

;----------------------------------------
; print_projected_record_header: Prints the header for the selected columns
print_projected_record_header:
    push r12
    push r13
    push r14
    push r15
    xor r12, r12
.main_loop:
    cmp r12, [select_indices_count]
    je .done_printing_line
    cmp r12, 0
    je .no_comma
    lea rsi, [comma_str]
    call printString
.no_comma:
    movzx r13, byte [select_indices + r12]
    lea r14, [header_buf]
    xor r15, r15
.find_field_loop:
    cmp r15, r13
    je .found_field
.scan_for_comma:
    cmp byte [r14], 0
    je .abort_line
    cmp byte [r14], ','
    jne .advance_ptr
    inc r15
    inc r14
    jmp .find_field_loop
.advance_ptr:
    inc r14
    jmp .scan_for_comma
.found_field:
    mov rdi, r14
    call print_field
    inc r12
    jmp .main_loop
.done_printing_line:
    lea rsi, [newline]
    call printString
.abort_line:
    pop r15
    pop r14
    pop r13
    pop r12
    ret

;----------------------------------------
; print_projected_record: Prints the selected fields from a record
print_projected_record:
    push r12
    push r13
    push r14
    push r15
    xor r12, r12
.main_loop:
    cmp r12, [select_indices_count]
    je .done_printing_line
    cmp r12, 0
    je .no_comma
    lea rsi, [comma_str]
    call printString
.no_comma:
    movzx r13, byte [select_indices + r12]
    lea r14, [record_buf]
    xor r15, r15
.find_field_loop:
    cmp r15, r13
    je .found_field
.scan_for_comma:
    cmp byte [r14], 0
    je .abort_line
    cmp byte [r14], ','
    jne .advance_ptr
    inc r15
    inc r14
    jmp .find_field_loop
.advance_ptr:
    inc r14
    jmp .scan_for_comma
.found_field:
    mov rdi, r14
    call print_field
    inc r12
    jmp .main_loop
.done_printing_line:
    lea rsi, [newline]
    call printString
.abort_line:
    pop r15
    pop r14
    pop r13
    pop r12
    ret

;----------------------------------------
; select_from handler
select_from:
    push r12
    push r13
    push r14
    push r15
    lea rdi, [line_buf]
    lea rsi, [str_FROM_padded]
    call find_substring
    test rax, rax
    je .syntax_err
    mov r12, rax
    mov rcx, r12
    sub rcx, line_buf
    sub rcx, 7
    lea rsi, [line_buf + 7]
.skip_ws_start:
    cmp rcx, 0
    jle .syntax_err
    cmp byte [rsi], ' '
    jne .copy_cols
    inc rsi
    dec rcx
    jmp .skip_ws_start
.copy_cols:
    clear_buffer select_cols_buf, 512
    mov rdi, select_cols_buf
    rep movsb
    mov byte [rdi], 0   ; After rep movsb, rdi is at the end. Null-terminate it.

    ; FIX: The original code incorrectly reset RDI here.
    ; Now, RDI is correctly positioned at the end of the string,
    ; perfect for a backwards trim.
.trim_loop:
    cmp rdi, select_cols_buf
    jle .trim_done          ; If we're at or before the start, stop.
    dec rdi                 ; Point to the last character.
    cmp byte [rdi], ' '
    jne .trim_done          ; If not a space, we're done.
    mov byte [rdi], 0       ; It is a space, so erase it.
    jmp .trim_loop          ; And check the character before it.
.trim_done:
    lea rsi, [r12 + 6]
    clear_buffer fname_buf, 128
    lea     rdi, [fname_buf]
    call    parse_token_from
    clear_buffer token_buf, 64
    lea     rdi, [token_buf]
    mov     rsi, rbx
    call    parse_token_from
    lea     rdi, [token_buf]
    lea     rsi, [str_WHERE]
    call    strcmp
    je      .has_where
    mov     byte [where_clause_buf], 0
    jmp     .open_table
.has_where:
    lea     rdi, [where_clause_buf]
    mov     rsi, rbx
    call    strcpy
.open_table:
    lea     rdi, [fname_buf]
.find_null:
    cmp     byte [rdi], 0
    je      .append_tbl
    inc     rdi
    jmp     .find_null
.append_tbl:
    mov     dword [rdi], '.tbl'
    mov     rax, sys_open
    lea     rdi, [fname_buf]
    mov     rsi, O_RDONLY
    syscall
    cmp     rax, 0
    jl      .tbl_not_found
    mov     r9, rax
    clear_buffer header_buf, 512
    mov     rax, sys_read
    mov     rdi, r9
    lea     rsi, [header_buf]
    mov     rdx, 511
    syscall
    mov     r10, rax
    xor     rcx, rcx
.find_header_nl_loop:
    cmp     rcx, r10
    jge     .setup_pointers
    cmp     byte [header_buf + rcx], NL
    jne     .inc_header_loop
    mov     byte [header_buf + rcx], 0
    mov     rdx, r10
    sub     rdx, rcx
    dec     rdx
    cmp     rdx, 0
    jle     .setup_pointers
    lea     rsi, [header_buf + rcx + 1]
    lea     rdi, [file_read_buf]
    mov     rcx, rdx
    rep     movsb
.setup_pointers:
    mov     qword [file_read_len], rdx
    lea     rax, [file_read_buf]
    mov     qword [file_read_ptr], rax

    lea rsi, [header_buf]
    call validate_header_format
    test rax, rax
    jne .bad_header_select

    jmp .setup_projection_indices
.inc_header_loop:
    inc     rcx
    jmp     .find_header_nl_loop
.setup_projection_indices:
    lea rdi, [select_cols_buf]
    lea rsi, [all_cols]
    call strcmp
    jne .map_names_to_indices
.handle_select_star:
    xor r12, r12
    lea r13, [header_buf]
.star_loop:
    mov byte [select_indices + r12], r12b
    inc r12
.star_find_comma:
    cmp byte [r13], 0
    je .star_done
    cmp byte [r13], ','
    je .star_next
    inc r13
    jmp .star_find_comma
.star_next:
    inc r13
    jmp .star_loop
.star_done:
    mov [select_indices_count], r12
    jmp .print_header_and_process_records
.map_names_to_indices:
    xor r12, r12
    lea r13, [select_cols_buf]
.map_loop:
    ; This loop now uses a proper tokenizer to handle "col1, col2, ..."
    clear_buffer token_buf, 64
    lea rdi, [token_buf]
    mov rsi, r13
    call parse_select_token
    mov r13, rbx ; Update main pointer in select_cols_buf

    cmp byte [token_buf], 0
    je .map_done_checking_cols

.map_find_col:
    lea rdi, [token_buf]    ; Use the isolated token for comparison
    lea rsi, [header_buf]
    xor r14, r14
.map_inner_loop:
    cmp byte [rsi], 0
    je .map_col_not_found
    
    ; FIX: Must preserve RDI and RSI around the call to strcmp_field,
    ; as it modifies them.
    push rdi
    push rsi
    call strcmp_field
    pop rsi
    pop rdi

    cmp rax, 0
    je .map_col_found
.map_next_header_col:
    inc r14
.map_find_hdr_comma:
    cmp byte [rsi], 0
    je .map_col_not_found
    cmp byte [rsi], ','
    je .map_after_hdr_comma
    inc rsi
    jmp .map_find_hdr_comma
.map_after_hdr_comma:
    inc rsi
    jmp .map_inner_loop
.map_col_found:
    mov byte [select_indices + r12], r14b
    inc r12

.map_next_user_col:
    ; After finding a column, advance past the next comma if it exists
    cmp byte [r13], 0
    je .map_done_checking_cols
    cmp byte [r13], ','
    jne .map_loop ; Should be a comma or null
    inc r13
    jmp .map_loop

.map_done_checking_cols:
    mov [select_indices_count], r12
    cmp r12, 0
    je .map_col_not_found ; If no columns were successfully mapped, error out.

.print_header_and_process_records:
    call print_projected_record_header

    ; If there's a WHERE clause, validate the column once
    cmp     byte [where_clause_buf], 0
    je      .skip_where_validate
    call    validate_where_column
    cmp     rax, 0
    jne     .select_done          ; abort if invalid
.skip_where_validate:

.read_record_loop:
    call    read_record
    cmp     rax, 0
    jle     .done_selecting
    cmp     byte [where_clause_buf], 0
    jne     .filter_record
.print_record:
    call    print_projected_record
    jmp     .read_record_loop
.filter_record:
    lea     rdi, [header_buf]
    lea     rsi, [record_buf]
    lea     rdx, [where_clause_buf]
    call    evaluate_where
    cmp     rax, 1
    je      .print_record
    jmp     .read_record_loop
.done_selecting:
    mov     rax, sys_close
    mov     rdi, r9
    syscall
    jmp .select_done
.tbl_not_found:
    lea     rsi, [err_tbl_not_found]
    call    printString
    jmp .select_done
.map_col_not_found:
    lea     rsi, [err_col_not_found]
    call    printString
    jmp .select_done
.syntax_err:
    lea     rsi, [err_invalid]
    call    printString
.select_done:
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    ret

.bad_header_select:
    mov     rax, sys_close
    mov     rdi, r9
    syscall
    lea     rsi, [err_tbl_corrupted]
    call    printString
    jmp     .select_done


;----------------------------------------
; delete_from handler
delete_from:
    push    r12
    push    r13
    push    r14
    push    r15

    ; 1. Parse 'FROM' keyword
    lea     rsi, [line_buf + 7] ; Skip 'DELETE '
    clear_buffer token_buf, 64
    lea     rdi, [token_buf]
    call    parse_token_from
    lea     rsi, [token_buf]
    lea     rdi, [str_FROM]
    call    strcmp
    jne     .syntax_err

    ; 2. Parse table name
    clear_buffer fname_buf, 128
    lea     rdi, [fname_buf]
    mov     rsi, rbx
    call    parse_token_from

    ; 3. Parse 'WHERE' keyword (it is mandatory for safety)
    clear_buffer token_buf, 64
    lea     rdi, [token_buf]
    mov     rsi, rbx
    call    parse_token_from
    lea     rdi, [token_buf]
    lea     rsi, [str_WHERE]
    call    strcmp
    jne     .where_missing_err

    ; 4. Copy the rest of the line as the WHERE clause
    lea     rdi, [where_clause_buf]
    mov     rsi, rbx
    call    strcpy

    ; 5. Open the original table file for reading
    lea     rdi, [fname_buf]
.find_null:
    cmp     byte [rdi], 0
    je      .append_tbl
    inc     rdi
    jmp     .find_null
.append_tbl:
    mov     dword [rdi], '.tbl'
    mov     rax, sys_open
    lea     rdi, [fname_buf]
    mov     rsi, O_RDONLY
    syscall
    cmp     rax, 0
    jl      .tbl_not_found
    mov     r9, rax         ; r9 = original file descriptor

    ; 6. Create a temporary file for writing
    clear_buffer tmp_fname_buf, 128
    lea     rdi, [tmp_fname_buf]
    lea     rsi, [fname_buf]
    call    strcpy
    lea     rdi, [tmp_fname_buf]
.find_null_tmp:
    cmp     byte [rdi], 0
    je      .append_tmp
    inc     rdi
    jmp .find_null_tmp
.append_tmp:
    mov     dword [rdi], '.tmp'
    mov     rax, sys_open
    lea     rdi, [tmp_fname_buf]
    mov     rsi, O_CREAT|O_WRONLY
    mov     rdx, sys_IRUSR|sys_IWUSR
    syscall
    cmp     rax, 0
    jl      .tmp_file_err
    mov     r10, rax        ; r10 = temporary file descriptor

    ; 7–8) Read header SAFELY, write it, and stage remaining rows into file_read_buf

    clear_buffer header_buf, 512
    mov     rax, sys_read
    mov     rdi, r9                 ; original fd
    lea     rsi, [header_buf]
    mov     rdx, 511
    syscall
    mov     r12, rax                ; bytes read (may include header+rows)
    xor     rcx, rcx
    mov     rbx, -1                 ; rbx = nl_idx, -1 => not found

; find first '\n'
.find_header_nl:
    cmp     rcx, r12
    jge     .scan_done
    cmp     byte [header_buf + rcx], NL
    je      .got_nl
    inc     rcx
    jmp     .find_header_nl

.got_nl:
    mov     rbx, rcx            ; index of '\n'

.scan_done:
    ; if no NL, treat whole read as header (degenerate, but ok)
    cmp     rbx, -1
    jne     .have_nl
    mov     rbx, r12            ; header length without NL (no rows staged)

.have_nl:
    ; handle CRLF: drop trailing '\r' before NL from header length
    mov     rdx, rbx
    cmp     rdx, 0
    jle     .no_cr
    dec     rdx
    cmp     byte [header_buf + rdx], 0x0D
    jne     .no_cr
    mov     rbx, rdx            ; shrink header length by 1

.no_cr:
    ; rbx = header_len (without NL/CR). Null-terminate for evaluate_where.
    mov     byte [header_buf + rbx], 0

    ; write header + '\n' to temp
    mov     rax, sys_write
    mov     rdi, r10            ; temp fd
    lea     rsi, [header_buf]
    mov     byte [header_buf + rbx], NL
    mov     rdx, rbx
    inc     rdx                 ; include NL
    syscall
    mov     byte [header_buf + rbx], 0    ; restore 0 for evaluate_where

    ; Stage remaining bytes (rows) already read into file_read_buf,
    ; so read_record will consume them before calling sys_read again.
    ; remaining starts right AFTER the '\n'
    mov     r8, r12             ; total bytes read
    cmp     rbx, -1
    je      .no_stage           ; no NL found → nothing to stage
    mov     rdx, r8             ; rdx = total
    sub     rdx, rbx
    dec     rdx                 ; subtract the '\n' itself
    jle     .no_stage

    ; copy rows from header_buf+(nl_idx+1) → file_read_buf
    lea     rsi, [header_buf + rbx + 1]
    lea     rdi, [file_read_buf]
    mov     rcx, rdx
    rep     movsb
    mov     qword [file_read_len], rdx
    lea     rax, [file_read_buf]
    mov     qword [file_read_ptr], rax
    jmp     .stage_done

.no_stage:
    mov     qword [file_read_len], 0
    lea     rax, [file_read_buf]
    mov     qword [file_read_ptr], rax

.stage_done:
    ; NOTE: the OS file offset on r9 is already advanced past what we read.
    ; After staged bytes are consumed, read_record will call sys_read on r9
    ; to get any remaining rows beyond the first 511 bytes.

    lea rsi, [header_buf]
    call validate_header_format
    test rax, rax
    jne .bad_header_delete

    call    validate_where_column
    cmp     rax, 0
    jne     .delete_done          ; abort if invalid

    ; 9. Loop through records, keeping ones that DON'T match the WHERE clause
.read_record_loop:
    call    read_record
    cmp     rax, 0
    jle     .done_filtering ; End of file
    
    ; Evaluate the condition for the current record
    lea     rdi, [header_buf]
    lea     rsi, [record_buf]
    lea     rdx, [where_clause_buf]
    call    evaluate_where
    
    cmp     rax, 1
    je      .read_record_loop ; Condition is TRUE, so DELETE this row (by not writing it)

    ; Condition is FALSE, so KEEP this row (write it to the temp file)
    mov     rdi, record_buf
    call    strlen
    mov     rdx, rax
    mov     rax, sys_write
    mov     rdi, r10
    lea     rsi, [record_buf]
    syscall
    
    ; Write a newline after the record
    mov     rax, sys_write
    mov     rdi, r10
    lea     rsi, [newline]
    mov     rdx, 1
    syscall
    jmp     .read_record_loop

.done_filtering:
    ; 10. Close both files
    mov     rax, sys_close
    mov     rdi, r9
    syscall
    mov     rax, sys_close
    mov     rdi, r10
    syscall

    ; 11. Delete the original file
    mov     rax, sys_unlink
    lea     rdi, [fname_buf]
    syscall

    ; 12. Rename the temporary file to the original filename
    mov     rax, sys_rename
    lea     rdi, [tmp_fname_buf]
    lea     rsi, [fname_buf]
    syscall
    jmp     .delete_done

.tbl_not_found:
    lea     rsi, [err_tbl_not_found]
    call    printString
    jmp     .delete_done
.where_missing_err:
    lea     rsi, [err_where_missing]
    call    printString
    jmp     .delete_done
.tmp_file_err:
    mov     rax, sys_close
    mov     rdi, r9 ; Close the original file before exiting
    syscall
.syntax_err:
    lea     rsi, [err_invalid]
    call    printString
.delete_done:
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    ret
   
.bad_header_delete:
    ; Close fds and remove temp, original untouched
    mov     rax, sys_close
    mov     rdi, r9
    syscall
    mov     rax, sys_close
    mov     rdi, r10
    syscall
    mov     rax, sys_unlink
    lea     rdi, [tmp_fname_buf]
    syscall
    lea     rsi, [err_tbl_corrupted]
    call    printString
    jmp     .delete_done


;----------------------------------------
_start:
    lea rax, [input_buf]
    mov qword [input_buf_ptr], rax
    mov qword [input_buf_len], 0
.repl:
    call get_line
    cmp rax, 1
    je .process_line
    clear_buffer input_buf, 1024
    mov rax, sys_read
    mov rdi, stdin
    lea rsi, [input_buf]
    mov rdx, 1024
    syscall
    cmp rax, 0
    jle program_exit
    mov qword [input_buf_len], rax
    lea rax, [input_buf]
    mov qword [input_buf_ptr], rax
    jmp .repl
.process_line:
    call process_command
    jmp .repl

;----------------------------------------
; get_line: Extracts one line from input_buf into line_buf
get_line:
    clear_buffer line_buf, 512
    mov     r11, [input_buf_ptr]
    mov     r10, [input_buf_len]
    lea     rbx, [input_buf]
    add     rbx, r10
    cmp     r11, rbx
    jge     .fail
    mov     r12, r11
.find_nl:
    cmp     r12, rbx
    jge     .found_end
    cmp     byte [r12], NL
    je      .found_end
    inc     r12
    jmp     .find_nl
.found_end:
    mov     rax, r12
    sub     rax, r11
    cmp     rax, 0
    je      .advance_and_retry
    
    ; NEW: Check for a preceding carriage return (\r) and adjust length
    mov     rdx, r12
    dec     rdx
    cmp     byte [rdx], 0xD ; Is the char before NL a CR?
    jne     .no_cr
    dec     rax             ; If yes, shorten the copy length by 1
.no_cr:
    cmp     rax, 0          ; If length is now 0 (line was only \r\n), retry
    je      .advance_and_retry
    
    lea     rdi, [line_buf]
    mov     rsi, r11
    mov     rcx, rax
    rep     movsb
    mov     byte [rdi], 0   ; Correctly null-terminate the string
    
    lea     rax, [r12 + 1]
    mov     qword [input_buf_ptr], rax
    mov     rax, 1
    ret
.advance_and_retry:
    lea     rax, [r12 + 1]
    mov     qword [input_buf_ptr], rax
    jmp     get_line
.fail:
    mov     rax, 0
    ret

;----------------------------------------
; process_command: Main command dispatcher
process_command:
    lea rsi, [line_buf]
    lea rdi, [exit_str]
    call strcmp
    je program_exit
    clear_buffer token_buf, 64

    lea rsi, [line_buf]
    lea rdi, [token_buf]
    call parse_token_from

    lea rsi, [token_buf]
    lea rdi, [str_CREATE]
    call strcmp
    je .handle_create

    lea rsi, [token_buf]
    lea rdi, [str_INSERT]
    call strcmp
    je .handle_insert

    lea rsi, [token_buf]
    lea rdi, [str_DESCRIBE]
    call strcmp
    je .handle_describe

    lea rsi, [token_buf]
    lea rdi, [str_DROP]
    call strcmp
    je .handle_drop

    lea rsi, [token_buf]
    lea rdi, [str_SHOW]
    call strcmp
    je .handle_show

    lea rsi, [token_buf]
    lea rdi, [str_SELECT]
    call strcmp
    je .handle_select

    lea rsi, [token_buf]
    lea rdi, [str_DELETE]
    call strcmp
    je .handle_delete

.syntax_err:
    lea rsi, [err_invalid]
    call printString
    ret
.handle_create:
    call create_table
    ret
.handle_insert:
    call insert_into
    ret
.handle_describe:
    call describe_table
    ret
.handle_drop:
    call drop_table
    ret
.handle_show:
    call show_tables
    ret
.handle_select:
    call select_from
    ret
.handle_delete:
    call delete_from
    ret


program_exit:
    mov rax, sys_exit
    xor rdi, rdi
    syscall
