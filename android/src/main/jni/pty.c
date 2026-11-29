#include <jni.h>
#include <errno.h>
#include <fcntl.h>
#include <pty.h>
#include <signal.h>
#include <sys/prctl.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <unistd.h>

// This library is loaded exclusively by the unexported isolated-UID terminal service.
JNIEXPORT jlong JNICALL Java_com_meetdesk_mobile_TerminalWorker_spawn
  (JNIEnv *env, jclass type, jint rows, jint cols) {
    struct winsize size = {.ws_row = rows, .ws_col = cols};
    int master = -1;
    long maxfd = sysconf(_SC_OPEN_MAX);
    pid_t parent = getpid();
    pid_t pid = forkpty(&master, NULL, NULL, &size);
    // Some Android releases deny isolated UIDs access to a devpts slave.
    // Keep the shell isolated and use a duplex stream on those systems.
    if (pid < 0) {
        int pair[2];
        if (socketpair(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0, pair) != 0) return -1;
        master = pair[0];
        pid = fork();
        if (pid == 0) {
            setsid();
            for (int i = 0; i < 3; ++i) if (dup2(pair[1], i) < 0) _exit(1);
        } else {
            close(pair[1]);
            if (pid < 0) { close(master); return -1; }
        }
    }
    if (pid == 0) {
        prctl(PR_SET_PDEATHSIG, SIGKILL);
        if (getppid() != parent) _exit(1);
        for (int i = 3; i < maxfd; ++i) close(i);
        chdir("/");
        char *const args[] = {"sh", "-i", NULL};
        char *const vars[] = {"TERM=xterm-256color","PATH=/system/bin","HOME=/","LANG=C.UTF-8",NULL};
        execve("/system/bin/sh", args, vars);
        _exit(127);
    }
    fcntl(master, F_SETFD, FD_CLOEXEC);
    return ((jlong)pid << 32) | (unsigned)master;
}

JNIEXPORT void JNICALL Java_com_meetdesk_mobile_TerminalWorker_size
  (JNIEnv *env, jclass type, jint fd, jint rows, jint cols) {
    struct winsize size = {.ws_row = rows, .ws_col = cols};
    ioctl(fd, TIOCSWINSZ, &size);
}

JNIEXPORT void JNICALL Java_com_meetdesk_mobile_TerminalWorker_reap
  (JNIEnv *env, jclass type, jint pid) {
    if (pid <= 0) return;
    kill(-pid, SIGKILL);
    kill(pid, SIGKILL);
    while (waitpid(pid,NULL,0) < 0 && errno == EINTR) {}
}
