CC ?= cc
CFLAGS ?= -O1 -g

all: bin/kmacs-s7d bin/kmacs-janetd

bin/kmacs-s7d: s7/host.c vendor/s7/s7.c vendor/s7/s7.h
	@mkdir -p bin
	$(CC) $(CFLAGS) -I vendor/s7 s7/host.c vendor/s7/s7.c -o $@ -lm -ldl

bin/kmacs-janetd: janet/host.c vendor/janet/janet.c vendor/janet/janet.h
	@mkdir -p bin
	$(CC) $(CFLAGS) -I vendor/janet janet/host.c vendor/janet/janet.c -o $@ -lm -ldl -lpthread

test: all
	test/run.sh

clean:
	rm -rf bin

.PHONY: all test clean
