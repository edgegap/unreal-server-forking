/* fork-signal: ask an Unreal server started with -WaitAndFork to fork one child.
 *
 * Usage: fork-signal <parent-pid> <child-index>
 *
 * Unreal waits for SIGRTMIN+1 and reads the integer sent with it (si_value):
 * the low 16 bits are the child index, the high 16 bits an optional "cookie".
 * The index names the child process (DS-<cookie>-<index>) and picks the file
 * <index> in -WaitAndForkCmdLinePath. `kill` cannot attach a value to a signal,
 * sigqueue(3) can.
 */
#include <errno.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

int main(int argc, char **argv)
{
	if (argc != 3) {
		fprintf(stderr, "usage: %s <parent-pid> <child-index 1-65535>\n", argv[0]);
		return 2;
	}
	pid_t pid = (pid_t)strtol(argv[1], NULL, 10);
	long index = strtol(argv[2], NULL, 10);
	if (pid <= 0 || index < 1 || index > 0xffff) {
		fprintf(stderr, "invalid pid or index\n");
		return 2;
	}
	union sigval value;
	value.sival_int = (int)index; /* cookie 0, index in the low 16 bits */
	if (sigqueue(pid, SIGRTMIN + 1, value) != 0) {
		fprintf(stderr, "sigqueue(%d, SIGRTMIN+1, %ld): %s\n", (int)pid, index, strerror(errno));
		return 1;
	}
	return 0;
}
