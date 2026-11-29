// <signal.h> for wasm: adds the signal-mask API that WASI's emulated signals lack.
// There are no asynchronous signals, so masks have no effect (src/whisk_posix.c).
#ifndef WHISK_SIGNAL_H
#define WHISK_SIGNAL_H
#include_next <signal.h>
#include <__typedef_sigset_t.h>
#ifndef SIG_UNBLOCK
#define SIG_BLOCK 0
#define SIG_UNBLOCK 1
#define SIG_SETMASK 2
int sigemptyset(sigset_t *set);
int sigfillset(sigset_t *set);
int sigaddset(sigset_t *set, int signum);
int pthread_sigmask(int how, const sigset_t *set, sigset_t *oldset);
#endif
#endif
