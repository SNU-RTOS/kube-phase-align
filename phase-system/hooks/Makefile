CC := gcc
CFLAGS := -O2 -Wall -Wextra -std=c11 -fPIC
.PHONY: all clean
all: libphase_hook.so
libphase_hook.so: phase_daemon_client.c phase_daemon_client.h phase_control.c phase_control.h libphase_hook.c
	$(CC) $(CFLAGS) -shared phase_daemon_client.c phase_control.c libphase_hook.c -ldl -lpthread -o $@
clean:
	rm -f libphase_hook.so *.o
