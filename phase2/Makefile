CC ?= cc
CFLAGS ?= -O2 -g -Wall -Wextra -pedantic

S7_DIR := ../phase0/vendor/s7
BIN := bin/kmacs-core
OBJECTS := bin/core.o bin/s7.o

all: $(BIN)

$(BIN): $(OBJECTS)
	$(CC) $(OBJECTS) -o $@ -lm -ldl

bin/core.o: core.c $(S7_DIR)/s7.h
	@mkdir -p bin
	$(CC) $(CFLAGS) -I$(S7_DIR) -c core.c -o $@

bin/s7.o: $(S7_DIR)/s7.c $(S7_DIR)/s7.h
	@mkdir -p bin
	$(CC) -O2 -w -I$(S7_DIR) -c $(S7_DIR)/s7.c -o $@

test: $(BIN)
	./test.sh
	./mcp-test.sh
	./viewer-test.sh
	./async-test.sh
	./journal-test.sh
	./disk-test.sh
	./merge-test.sh
	./lsp-test.sh

clean:
	rm -rf bin

.PHONY: all test clean
