all: build

build:
	$(MAKE) -C kakoune/src

test: build
	cd kakoune/test && LC_ALL=C.UTF-8 ./run
	phase1/run.sh
	bridge/test.sh
	$(MAKE) -C phase2 test

phase2-test:
	$(MAKE) -C phase2 test

phase0-test:
	$(MAKE) -C phase0
	phase0/test/run.sh

clean:
	$(MAKE) -C kakoune/src clean
	$(MAKE) -C phase0 clean
	$(MAKE) -C phase2 clean

.PHONY: all build test phase0-test phase2-test clean
