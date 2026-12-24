// XNU's kernel code as darlingserver wraps it ("duct tape"): what we call. What it calls is in its own hooks.h.
#pragma once
#define __attribute__(x)
typedef int pid_t;
#include <darlingserver/duct-tape/hooks.h>

// from darlingserver/duct-tape.h
extern "C" {
void dtape_init(const dtape_hooks_t *);
void dtape_init_in_thread();
void dtape_timer_fired();
dtape_task_t *dtape_task_create(dtape_task_t *parent, u32 nsid, void *context, int arch);
void dtape_task_inherit_late(dtape_task_t *, dtape_task_t *parent);
extern bool (*dtape_message_filter)(void *context, void *port, int id, void *body, size_t size);
void *dtape_task_bootstrap(dtape_task_t *);
dtape_thread_t *dtape_thread_create(dtape_task_t *, u64 nsid, void *context);
u32 dtape_task_self_trap();
u32 dtape_host_self_trap();
u32 dtape_thread_self_trap();
u32 dtape_mach_reply_port();
u32 dtape_thread_get_special_reply_port();
u32 dtape_mk_timer_create();
void dtape_thread_entering(dtape_thread_t *);
void dtape_thread_exiting(dtape_thread_t *);
void dtape_thread_dying(dtape_thread_t *);
void dtape_thread_retain(dtape_thread_t *);
void dtape_thread_release(dtape_thread_t *);
void dtape_task_retain(dtape_task_t *);
void dtape_task_release(dtape_task_t *);
void dtape_task_dying(dtape_task_t *);
int dtape_spawn_port_actions_prepare(const u32 *names, u32 bootstrap, u32 registered, dtape_spawn_port_actions **);
int dtape_spawn_port_actions_apply(dtape_task_t *, dtape_spawn_port_actions *);
void dtape_spawn_port_actions_destroy(dtape_spawn_port_actions *);
void dtape_thread_set_handles(dtape_thread_t *, uintptr_t pthread, uintptr_t dispatch_qaddr);
dtape_thread_t *dtape_thread_for_port(u32);
void *dtape_thread_context(dtape_thread_t *);
int dtape_thread_load_state_from_user(dtape_thread_t *, int arch, uintptr_t, uintptr_t);
int dtape_thread_save_state_to_user(dtape_thread_t *, int arch, uintptr_t, uintptr_t);
void dtape_thread_set_exception_state(dtape_thread_t *, const dtape_exception_state_t *);
void dtape_thread_process_signal(dtape_thread_t *, int bsd, int lin, int code, uintptr_t addr);
void dtape_thread_wait_while_user_suspended(dtape_thread_t *);
void dtape_thread_sigexc_enter(dtape_thread_t *, bool transparent);
void dtape_thread_sigexc_enter2(dtape_thread_t *);
void dtape_thread_sigexc_exit(dtape_thread_t *);
int dtape_thread_pthread_canceled(dtape_thread_t *, int);
bool dtape_thread_pthread_testcancel(dtape_thread_t *);
bool dtape_thread_pthread_markcancel(dtape_thread_t *, bool *);
void dtape_thread_returning_to_user(dtape_thread_t *);
void dtape_task_uidgid(dtape_task_t *, int, int, int *, int *);
void dtape_task_set_dyld_info(dtape_task_t *, u64, u64);
void dtape_task_set_executable_path(dtape_task_t *, const char *);
void dtape_task_set_executable_uuid(dtape_task_t *, const u8 *);
void dtape_task_get_proc_identifiers(dtape_task_t *, u64 *, u64 *, int32_t *);
int dtape_task_register_shared_memory(dtape_task_t *, int fd, u64, u64);
int dtape_task_unregister_shared_memory(dtape_task_t *, u64, u64);
dtape_fileport_result_t dtape_fileport_makeport(dtape_task_t *, int, u32 *);
dtape_fileport_result_t dtape_fileport_makefd(dtape_task_t *, u32, int *);
u32 dtape_csr_default_config();
struct dtape_kqchan_mach_port *dtape_kqchan_mach_port_create(dtape_task_t *, u32 port, u64 buffer, u64 size, u64 flags,
                                                             void (*notify)(void *), void *);
void dtape_kqchan_mach_port_destroy(dtape_kqchan_mach_port *);
void dtape_kqchan_mach_port_modify(dtape_kqchan_mach_port *, u64 buffer, u64 size, u64 flags);
void dtape_kqchan_mach_port_disable_notifications(dtape_kqchan_mach_port *);
bool dtape_kqchan_mach_port_has_events(dtape_kqchan_mach_port *);
void dtape_kqchan_mach_port_told(dtape_kqchan_mach_port *);
bool dtape_kqchan_mach_port_fill(dtape_kqchan_mach_port *, dtape_thread_t *, void *reply, u64 buffer, u64 size,
                                 bool stack);
void *current_thread();
int clear_wait(void *thread, int result);
}
