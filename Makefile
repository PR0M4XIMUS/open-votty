ODIN ?= odin
TESTS ?= /tmp/votty-tests

release:
	$(ODIN) build src -out:votty -o:speed -vet -strict-style

debug:
	$(ODIN) build src -out:votty-debug -debug -vet -strict-style

check:
	$(ODIN) check src -vet -strict-style
	$(ODIN) check src/term -no-entry-point -vet -strict-style

# test sources live outside the repository
test:
	$(ODIN) test $(TESTS) -collection:votty=src -vet -define:ODIN_TEST_THREADS=1

clean:
	rm -f votty votty-debug

.PHONY: release debug check test clean
