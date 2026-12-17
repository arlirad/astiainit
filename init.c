#include <sys/wait.h>

#include <errno.h>
#include <signal.h>
#include <stdio.h>
#include <unistd.h>

/* Run a child to completion.  Returns its exit status, or -1 when it could not
 * be started.  PID 1 must also collect unrelated orphans, so the wait loop
 * only stops when this child reports. */
static int run_child(const char* path, char* const argv[]) {
    const int child = spawnve(path, argv, NULL);
    if (child < 0) {
        fprintf(stderr, "init: cannot start %s: errno=%d\n", path, errno);

        return -1;
    }

    for (;;) {
        int status = 0;
        int reaped = waitpid(child, &status, 0);

        if (reaped == child)
            return WIFEXITED(status) ? WEXITSTATUS(status) : -1;

        if (reaped < 0 && errno == EINTR)
            continue;

        return -1;
    }
}

/* PID 1 is deliberately boring: kernel bootstrap has already mounted devfs
 * and installed the inherited console streams.  mountd brings up everything
 * listed in /etc/mountd (including a root pivot), then dbusd owns the message
 * bus every later service may use, and daemond is the sole owner of
 * /etc/daemond units and of service children, so init never competes for
 * their waits.  dbusd runs beside daemond; init stops it when daemond ends. */
int main(void) {
    /* First-user smoke marker: reaching this line proves the kernel entered
     * userspace, crt0 ran, and libc's syscall path works (getpid + stdio).
     * stderr is unbuffered, so it survives a later exit or fault. */
    fprintf(stderr, "init: userspace entry pid=%d\n", (int) getpid());

    char* const mountd_argv[] = {(char*) "/sbin/mountd", NULL};

    const int mountd_status = run_child("/sbin/mountd", mountd_argv);

    if (mountd_status < 0)
        fprintf(stderr, "init: mountd failed\n");
    else if (mountd_status != 0)
        fprintf(stderr, "init: mountd exited status=%d\n", mountd_status);

    char* const dbusd_argv[] = {(char*) "/sbin/dbusd", (char*) "--config",
                                (char*) "/etc/dbusd/bus.yaml", NULL};

    const int dbusd = spawnve("/sbin/dbusd", dbusd_argv, NULL);

    if (dbusd < 0)
        fprintf(stderr, "init: cannot start /sbin/dbusd: errno=%d\n", errno);
    else
        fprintf(stderr, "init: dbusd started\n");

    char* const argv[] = {(char*) "/sbin/daemond", NULL};

    int status  = 0;
    int daemond = spawnve("/sbin/daemond", argv, NULL);
    if (daemond < 0) {
        fprintf(stderr, "init: cannot start /sbin/daemond: errno=%d\n", errno);

        return 1;
    }

    fprintf(stderr, "init: daemond started\n");

    for (;;) {
        int child = waitpid(-1, &status, 0);
        if (child == daemond)
            break;

        if (child < 0 && errno == EINTR)
            continue;

        if (child < 0) {
            fprintf(stderr, "init: daemond wait failed\n");

            return 1;
        }

        /* PID 1 must collect unrelated orphaned descendants too; only
         * daemond's status determines the result of the bootstrap. */
    }

    if (dbusd > 0) {
        (void) kill(dbusd, SIGTERM);

        int dbusd_status = 0;

        while (waitpid(dbusd, &dbusd_status, 0) < 0 && errno == EINTR) {
        }
    }

    fprintf(stderr, "init: daemond exited status=%d\n", status);

    if (!WIFEXITED(status) || WEXITSTATUS(status) != 0) {
        if (WIFSIGNALED(status))
            fprintf(stderr, "init: daemond terminated by signal %d\n", WTERMSIG(status));

        fprintf(stderr, "init: daemond failed\n");

        return 1;
    }

    fprintf(stderr, "init: clean shutdown\n");

    return 0;
}
