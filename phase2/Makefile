CC ?= cc
CFLAGS ?= -O2 -g -Wall -Wextra -pedantic

S7_DIR := ../phase0/vendor/s7
TS_DIR := ../kakoune/src/tree-sitter
BIN := bin/kmacs-core
OBJECTS := bin/core.o bin/s7.o bin/ts-lib.o bin/ts-c.o bin/ts-scheme.o

all: $(BIN)

$(BIN): $(OBJECTS)
	$(CC) $(LDFLAGS) $(OBJECTS) -o $@ -lm -ldl

bin/core.o: core.c $(S7_DIR)/s7.h $(TS_DIR)/lib/include/tree_sitter/api.h
	@mkdir -p bin
	$(CC) $(CFLAGS) -I$(S7_DIR) -I$(TS_DIR)/lib/include -c core.c -o $@

bin/s7.o: $(S7_DIR)/s7.c $(S7_DIR)/s7.h
	@mkdir -p bin
	$(CC) -O2 -w -I$(S7_DIR) -c $(S7_DIR)/s7.c -o $@

bin/ts-lib.o: $(TS_DIR)/lib/src/lib.c
	@mkdir -p bin
	$(CC) -O2 -g -std=gnu11 -I$(TS_DIR)/lib/src -I$(TS_DIR)/lib/include -c $< -o $@

bin/ts-c.o: $(TS_DIR)/grammars/c/parser.c
	@mkdir -p bin
	$(CC) -O2 -g -std=gnu11 -I$(TS_DIR)/grammars/c -c $< -o $@

bin/ts-scheme.o: $(TS_DIR)/grammars/scheme/parser.c
	@mkdir -p bin
	$(CC) -O2 -g -std=gnu11 -I$(TS_DIR)/grammars/scheme -c $< -o $@

test: $(BIN)
	./test.sh
	./mcp-test.sh
	./viewer-test.sh
	./async-test.sh
	./journal-test.sh
	./disk-test.sh
	./merge-test.sh
	./lsp-test.sh
	./acp-test.sh
	./config-test.sh
	./permission-test.sh
	./lifecycle-test.sh
	./tmux-test.sh
	./property-test.sh
	./surface-test.sh
	./qa/run.sh smoke

qa: $(BIN)
	./qa/run.sh full

clean:
	rm -rf bin

.PHONY: all test qa clean
